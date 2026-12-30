import CoreGraphics

/// Geometry for moving and resizing a window from the keyboard, with every
/// system dependency removed. All rects are top-left origin, as AX uses.
enum Nudge {
    enum Direction { case left, right, up, down }

    static let step: CGFloat = 40
    static let fineStep: CGFloat = 10
    static let minSize = CGSize(width: 120, height: 80)

    /// How much of the title bar has to stay on a display, so that a window can
    /// always be found again with the mouse.
    private static let grip = CGSize(width: 80, height: 20)
    /// Furthest a single press may jump to get past a menu bar or Dock lying
    /// between two displays.
    private static let maxHop: CGFloat = 240

    /// `screens` are the visible frames, without menu bar and Dock.
    static func move(_ r: CGRect, _ dir: Direction, by step: CGFloat, screens: [CGRect]) -> CGRect {
        let wanted = shifted(r, dir, step)
        if reachable(wanted, screens) { return wanted }

        // Go up to the edge first; only a press made at the edge crosses over.
        let clamped = clamp(wanted, dir, screens: screens, from: r)
        if clamped != r { return clamped }

        var distance = step * 2
        while distance <= maxHop {
            let hop = shifted(r, dir, distance)
            if reachable(hop, screens) { return hop }
            distance += step
        }
        return r
    }

    /// The top-left corner stays put: right and down grow, left and up shrink.
    static func resize(_ r: CGRect, _ dir: Direction, by step: CGFloat) -> CGRect {
        var out = r
        switch dir {
        case .left:  out.size.width  = max(min(r.width, minSize.width), r.width - step)
        case .right: out.size.width  = r.width + step
        case .up:    out.size.height = max(min(r.height, minSize.height), r.height - step)
        case .down:  out.size.height = r.height + step
        }
        return out
    }

    private static func shifted(_ r: CGRect, _ dir: Direction, _ d: CGFloat) -> CGRect {
        switch dir {
        case .left:  return r.offsetBy(dx: -d, dy: 0)
        case .right: return r.offsetBy(dx: d, dy: 0)
        case .up:    return r.offsetBy(dx: 0, dy: -d)
        case .down:  return r.offsetBy(dx: 0, dy: d)
        }
    }

    private static func reachable(_ r: CGRect, _ screens: [CGRect]) -> Bool {
        let needed = min(grip.width, r.width)
        return screens.contains { s in
            r.minY >= s.minY && r.minY + grip.height <= s.maxY
                && min(r.maxX, s.maxX) - max(r.minX, s.minX) >= needed
        }
    }

    /// Limits movement along `dir` only, and never moves the window backwards.
    private static func clamp(_ r: CGRect, _ dir: Direction, screens: [CGRect], from old: CGRect) -> CGRect {
        guard let i = Screens.index(of: old, in: screens) else { return r }
        let s = screens[i]
        let gripX = min(grip.width, r.width)
        var out = r
        switch dir {
        case .left:  out.origin.x = min(old.minX, max(r.minX, s.minX + gripX - r.width))
        case .right: out.origin.x = max(old.minX, min(r.minX, s.maxX - gripX))
        case .up:    out.origin.y = min(old.minY, max(r.minY, s.minY))
        case .down:  out.origin.y = max(old.minY, min(r.minY, s.maxY - grip.height))
        }
        return out
    }
}
