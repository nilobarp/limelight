import AppKit
import ApplicationServices

let ourPID = ProcessInfo.processInfo.processIdentifier

enum Log {
    static var verbose = UserDefaults.standard.bool(forKey: "verbose")
    static func d(_ s: @autoclosure () -> String) {
        guard verbose else { return }
        FileHandle.standardError.write(("[limelight] " + s() + "\n").data(using: .utf8)!)
    }
}

// MARK: - window graph

struct Win {
    let id: CGWindowID
    let pid: pid_t
    let owner: String
    let bounds: CGRect
}

enum WindowGraph {
    /// Front-to-back, current Space only, normal window layering
    static func onScreen() -> [Win] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return raw.compactMap { d in
            guard let id    = d[kCGWindowNumber as String] as? CGWindowID,
                  let pid   = d[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = d[kCGWindowLayer as String] as? Int, layer == 0,
                  let bd    = d[kCGWindowBounds as String] as? [String: Any],
                  let rect  = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  rect.width > 40, rect.height > 40
            else { return nil }
            return Win(id: id, pid: pid,
                       owner: d[kCGWindowOwnerName as String] as? String ?? "?",
                       bounds: rect)
        }
    }
}

// MARK: - screens

enum Screens {
    /// NSScreen frames are bottom-left origin; CGWindow bounds are top-left. Flip.
    static func cgFrame(of screen: NSScreen) -> CGRect { flip(screen.frame, on: screen) }

    static var cgFrames: [CGRect] { NSScreen.screens.map(cgFrame(of:)) }

    /// Without the menu bar and Dock.
    static var cgVisibleFrames: [CGRect] { NSScreen.screens.map { flip($0.visibleFrame, on: $0) } }

    private static func flip(_ f: CGRect, on screen: NSScreen) -> CGRect {
        let flipRef = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        return CGRect(x: f.minX, y: flipRef - f.maxY, width: f.width, height: f.height)
    }

    /// Index of the screen a window mostly lives on.
    static func index(of rect: CGRect, in frames: [CGRect]) -> Int? {
        var best: (idx: Int, area: CGFloat)?
        for (i, f) in frames.enumerated() {
            let s = f.intersection(rect).size
            let area = s.width * s.height
            if area > 0, best == nil || area > best!.area { best = (i, area) }
        }
        return best?.idx
    }
}

// MARK: - accessibility

enum AX {
    static var trusted: Bool { AXIsProcessTrusted() }

    @discardableResult
    static func requestTrust() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func element(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    /// Private but ancient HIServices symbol; resolved at runtime so a missing
    /// symbol degrades to raising whole apps rather than failing to launch.
    private static let getWindowID: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        // RTLD_DEFAULT — dlopen(nil) only searches the main executable's handle,
        // and this symbol lives in HIServices.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "_AXUIElementGetWindow") else {
            Log.d("_AXUIElementGetWindow unavailable — falling back to whole-app raises")
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }()

    static var canTargetWindows: Bool { getWindowID != nil }

    /// CGWindowID -> AX element, for the windows of one app.
    static func windowMap(pid: pid_t) -> [CGWindowID: AXUIElement] {
        guard let fn = getWindowID else { return [:] }
        var out: [CGWindowID: AXUIElement] = [:]
        for w in windows(of: pid) where !isMinimized(w) {
            var id: CGWindowID = 0
            if fn(w, &id) == .success, id != 0 { out[id] = w }
        }
        return out
    }

    @discardableResult
    static func raise(_ w: AXUIElement) -> Bool {
        AXUIElementPerformAction(w, kAXRaiseAction as CFString) == .success
    }

    static func windows(of pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        return attr(app, kAXWindowsAttribute as String) as? [AXUIElement] ?? []
    }

    static func isMinimized(_ w: AXUIElement) -> Bool {
        (attr(w, kAXMinimizedAttribute as String) as? Bool) ?? false
    }

    /// Raises every non-minimised window of `pid`, back-to-front so the app's
    /// own frontmost window ends on top. Returns how many raises succeeded.
    @discardableResult
    static func raiseAll(pid: pid_t) -> Int {
        var ok = 0
        for w in windows(of: pid).reversed() where !isMinimized(w) {
            if AXUIElementPerformAction(w, kAXRaiseAction as CFString) == .success { ok += 1 }
        }
        return ok
    }

    static func frontmostIsFullscreen() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return focusedWindow(of: front.processIdentifier).map(isFullscreen) ?? false
    }

    static func focusedWindow(of pid: pid_t) -> AXUIElement? {
        element(attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String))
    }

    static func isFullscreen(_ w: AXUIElement) -> Bool {
        (attr(w, "AXFullScreen") as? Bool) ?? false
    }

    static func isSettable(_ el: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, name as CFString, &settable) == .success
            && settable.boolValue
    }

    // MARK: frames - top-left origin, like CGWindow bounds

    static func frame(of w: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = value(attr(w, kAXPositionAttribute as String)),
              let s = value(attr(w, kAXSizeAttribute as String)),
              AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func setPosition(_ w: AXUIElement, _ p: CGPoint) {
        var p = p
        guard let v = AXValueCreate(.cgPoint, &p) else { return }
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
    }

    static func setSize(_ w: AXUIElement, _ s: CGSize) {
        var s = s
        guard let v = AXValueCreate(.cgSize, &s) else { return }
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
    }

    private static func value(_ ref: CFTypeRef?) -> AXValue? {
        guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        return (ref as! AXValue)
    }
}

// MARK: - AX observers

private final class ObserverBox {
    let fire: () -> Void
    init(_ f: @escaping () -> Void) { fire = f }
}

private func axCallback(_ _o: AXObserver, _ _e: AXUIElement, _ _n: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<ObserverBox>.fromOpaque(refcon).takeUnretainedValue().fire()
}

/// Watches one app for the events that can disturb the bright band.
/// Deliberately not subscribed to focused-window changes: our own raises cause
/// those, and they never change which app is bright.
final class AppObserver {
    private let observer: AXObserver
    private let element: AXUIElement
    private let box: ObserverBox
    private static let notifications = [
        kAXWindowCreatedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    init?(pid: pid_t, onChange: @escaping () -> Void) {
        var obs: AXObserver?
        guard AXObserverCreate(pid, axCallback, &obs) == .success, let obs else { return nil }
        observer = obs
        element = AXUIElementCreateApplication(pid)
        box = ObserverBox(onChange)
        let ref = Unmanaged.passUnretained(box).toOpaque()
        for n in Self.notifications {
            AXObserverAddNotification(observer, element, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    deinit {
        for n in Self.notifications {
            AXObserverRemoveNotification(observer, element, n as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
}
