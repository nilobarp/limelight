import AppKit
import Carbon.HIToolbox

/// Keyboard control of the focused window. While a window is grabbed, an event
/// tap turns keys into moves and resizes, and nothing typed reaches the app.
///
/// A tap rather than more Carbon hot keys, because those do not auto-repeat and
/// would claim the bare arrow keys system-wide. The tap exists only during a
/// grab, so ordinary typing never passes through Limelight.
final class WindowGrab {
    private struct Session {
        let window: AXUIElement
        let pid: pid_t
        let original: CGRect
        var target: CGRect
        var screen: Int?
        var lastKey = Date.distantPast
        var applyScheduled = false
        let icon: NSImage?
        let name: String
    }

    private let engine: Engine
    private var session: Session?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    init(engine: Engine) {
        self.engine = engine
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    func toggle() {
        if session == nil { begin() } else { finish() }
    }

    // MARK: session

    private func begin() {
        guard AX.trusted else {
            AX.requestTrust()
            HUD.shared.show(icon: nil, title: "Can't grab windows yet", detail: "Needs Accessibility")
            return
        }
        // Secure input hides keystrokes from taps, so the keys would go to the
        // app - quite possibly into a password field.
        guard !IsSecureEventInputEnabled() else {
            HUD.shared.show(icon: nil, title: "Can't grab a window now",
                            detail: "Secure keyboard entry is on")
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ourPID,
              let window = AX.focusedWindow(of: app.processIdentifier),
              !AX.isFullscreen(window),
              AX.isSettable(window, kAXPositionAttribute as String),
              let frame = AX.frame(of: window)
        else {
            HUD.shared.show(icon: nil, title: "No window to grab")
            return
        }
        // A hung app must not hang us, or the tap with us.
        AXUIElementSetMessagingTimeout(window, 0.25)

        guard installTap() else {
            HUD.shared.show(icon: nil, title: "Can't grab a window now")
            return
        }
        let name = app.localizedName ?? "window"
        session = Session(window: window, pid: app.processIdentifier,
                          original: frame, target: frame,
                          screen: Screens.index(of: frame, in: Screens.cgFrames),
                          icon: app.icon, name: name)
        HUD.shared.show(icon: app.icon, title: "Grabbed \(name)",
                        detail: "Arrows move · ⇧ resize · ⌥ fine · ⏎ done · esc undo",
                        sticky: true)
    }

    private func finish(undo: Bool = false) {
        guard let s = session else { return }
        if undo {
            AX.setPosition(s.window, s.original.origin)
            AX.setSize(s.window, s.original.size)
            // The first move can be constrained by the size it had at the time.
            AX.setPosition(s.window, s.original.origin)
        } else if s.applyScheduled {
            apply()
        }
        session = nil
        removeTap()
        engine.windowMoved()
        HUD.shared.show(icon: s.icon, title: undo ? "Put \(s.name) back" : "Released \(s.name)")
    }

    @objc private func appActivated(_ n: Notification) {
        let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let s = session, app?.processIdentifier != s.pid { finish() }
    }

    // MARK: moving

    private func nudge(_ dir: Nudge.Direction, resize: Bool, fine: Bool) {
        guard var s = session else { return }

        // Apps can refuse a frame, e.g. below their minimum size. Pick up where
        // the window really is once keys pause, but tolerate small differences:
        // terminals snap to whole cells, and adopting that would make fine steps
        // round back to nothing.
        if Date().timeIntervalSince(s.lastKey) > 0.25 {
            guard let actual = AX.frame(of: s.window) else {
                // Window gone. Deferred: this runs inside the tap's own callback.
                DispatchQueue.main.async { [weak self] in self?.finish() }
                return
            }
            let off = max(abs(actual.minX - s.target.minX), abs(actual.minY - s.target.minY),
                          abs(actual.width - s.target.width), abs(actual.height - s.target.height))
            if off > Nudge.step { s.target = actual }
        }
        s.lastKey = Date()

        let step = fine ? Nudge.fineStep : Nudge.step
        s.target = resize
            ? Nudge.resize(s.target, dir, by: step)
            : Nudge.move(s.target, dir, by: step, screens: Screens.cgVisibleFrames)

        // Coalesced, and off the tap callback, which has a watchdog.
        let schedule = !s.applyScheduled
        s.applyScheduled = true
        session = s
        if schedule { DispatchQueue.main.async { [weak self] in self?.apply() } }
    }

    private func apply() {
        guard var s = session, s.applyScheduled else { return }
        s.applyScheduled = false
        let now = AX.frame(of: s.window)
        if now?.origin != s.target.origin { AX.setPosition(s.window, s.target.origin) }
        if now?.size != s.target.size { AX.setSize(s.window, s.target.size) }

        // Each display has its own scrim, so changing display changes both.
        let screen = Screens.index(of: s.target, in: Screens.cgFrames)
        let crossed = screen != s.screen
        s.screen = screen
        session = s
        if crossed { engine.windowMoved() }
    }

    // MARK: keys

    /// Returns true when the event has been consumed.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard session != nil else { return false }
        // Reaching for the mouse ends the grab, and the click goes through.
        guard type == .keyDown else {
            DispatchQueue.main.async { [weak self] in self?.finish() }
            return false
        }

        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let f = event.flags
        if f.contains(.maskCommand) || f.contains(.maskControl) {
            // Any other shortcut ends the grab and does its usual job. Our own is
            // swallowed, or the hot key would fire and grab the window again.
            let ours = key == Int(HotkeyManager.keyG)
                && f.contains(.maskCommand) && f.contains(.maskAlternate)
                && !f.contains(.maskControl) && !f.contains(.maskShift)
            // Still held down from starting the grab.
            if ours, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
            DispatchQueue.main.async { [weak self] in self?.finish() }
            return ours
        }

        let dir: Nudge.Direction
        switch key {
        case kVK_LeftArrow, kVK_ANSI_H:  dir = .left
        case kVK_DownArrow, kVK_ANSI_J:  dir = .down
        case kVK_UpArrow, kVK_ANSI_K:    dir = .up
        case kVK_RightArrow, kVK_ANSI_L: dir = .right
        case kVK_Return, kVK_ANSI_KeypadEnter:
            DispatchQueue.main.async { [weak self] in self?.finish() }
            return true
        case kVK_Escape:
            DispatchQueue.main.async { [weak self] in self?.finish(undo: true) }
            return true
        default:
            return true   // a stray key must not type into the app
        }
        nudge(dir, resize: f.contains(.maskShift), fine: f.contains(.maskAlternate))
        return true
    }

    // MARK: tap

    private func installTap() -> Bool {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                             place: .headInsertEventTap,
                                             options: .defaultTap,
                                             eventsOfInterest: mask,
                                             callback: windowGrabCallback,
                                             userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let src = CFMachPortCreateRunLoopSource(nil, newTap, 0)
        else {
            Log.d("window grab tap could not be created")
            return false
        }
        tap = newTap
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        return true
    }

    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    fileprivate func reenable() {
        guard let tap else { return }
        Log.d("window grab tap was disabled by the system — re-enabling")
        CGEvent.tapEnable(tap: tap, enable: true)
    }
}

private func windowGrabCallback(proxy: CGEventTapProxy, type: CGEventType,
                                event: CGEvent,
                                refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let me = Unmanaged<WindowGrab>.fromOpaque(refcon).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        me.reenable()
        return nil
    }
    return me.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}
