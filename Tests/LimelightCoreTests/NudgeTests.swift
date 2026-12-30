import XCTest
import CoreGraphics
@testable import LimelightCore

/// Moving and resizing from the keyboard. The danger is stranding a window
/// where it cannot be reached, or trapping it on one display.
final class NudgeTests: XCTestCase {
    // Visible frames: a 30pt menu bar is already taken off the top.
    private let main = CGRect(x: 0, y: 30, width: 1000, height: 970)
    private let right = CGRect(x: 1000, y: 30, width: 1000, height: 970)
    private let above = CGRect(x: 0, y: -970, width: 1000, height: 970)

    private func press(_ r: CGRect, _ d: Nudge.Direction, times: Int = 1,
                       by step: CGFloat = Nudge.step, on screens: [CGRect]) -> CGRect {
        (0..<times).reduce(r) { r, _ in Nudge.move(r, d, by: step, screens: screens) }
    }

    func testMovesOneStepAndKeepsItsSize() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        XCTAssertEqual(press(r, .right, on: [main]), r.offsetBy(dx: 40, dy: 0))
        XCTAssertEqual(press(r, .left, on: [main]), r.offsetBy(dx: -40, dy: 0))
        XCTAssertEqual(press(r, .up, on: [main]), r.offsetBy(dx: 0, dy: -40))
        XCTAssertEqual(press(r, .down, on: [main]), r.offsetBy(dx: 0, dy: 40))
    }

    func testStopsFlushWithTheMenuBar() {
        let r = CGRect(x: 200, y: 50, width: 400, height: 300)
        XCTAssertEqual(press(r, .up, on: [main]).minY, 30)
        XCTAssertEqual(press(r, .up, times: 20, on: [main]).minY, 30)
    }

    func testAlwaysLeavesSomethingToGrab() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        XCTAssertEqual(press(r, .left, times: 100, on: [main]).maxX, 80)
        XCTAssertEqual(press(r, .right, times: 100, on: [main]).minX, 920)
        XCTAssertEqual(press(r, .down, times: 100, on: [main]).minY, 980)
    }

    func testCrossesToTheDisplayBeside() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        XCTAssertGreaterThanOrEqual(press(r, .right, times: 30, on: [main, right]).minX, 1000)
    }

    /// The menu bar is a gap between stacked displays, which steps smaller than
    /// it would otherwise never get across.
    func testCrossesTheMenuBarToTheDisplayAboveAndBack() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        for step in [Nudge.step, Nudge.fineStep] {
            let up = press(r, .up, times: 60, by: step, on: [main, above])
            XCTAssertLessThan(up.minY, 0, "step \(step)")
            let down = press(up, .down, times: 60, by: step, on: [main, above])
            XCTAssertGreaterThanOrEqual(down.minY, 30, "step \(step)")
        }
    }

    func testAWindowAlreadyOffTheEdgeIsNotPushedBackwards() {
        let r = CGRect(x: 980, y: 200, width: 400, height: 300)
        XCTAssertEqual(press(r, .right, on: [main]), r)
        XCTAssertEqual(press(r, .left, on: [main]).minX, 940)
    }

    func testResizeKeepsTheTopLeftCorner() {
        let r = CGRect(x: 200, y: 200, width: 400, height: 300)
        XCTAssertEqual(Nudge.resize(r, .right, by: 40), CGRect(x: 200, y: 200, width: 440, height: 300))
        XCTAssertEqual(Nudge.resize(r, .left, by: 40), CGRect(x: 200, y: 200, width: 360, height: 300))
        XCTAssertEqual(Nudge.resize(r, .down, by: 40), CGRect(x: 200, y: 200, width: 400, height: 340))
        XCTAssertEqual(Nudge.resize(r, .up, by: 40), CGRect(x: 200, y: 200, width: 400, height: 260))
    }

    func testShrinkingStopsAtTheMinimumAndNeverGrowsATinyWindow() {
        let r = CGRect(x: 0, y: 30, width: 130, height: 60)
        XCTAssertEqual(Nudge.resize(r, .left, by: 40).width, Nudge.minSize.width)
        XCTAssertEqual(Nudge.resize(r, .up, by: 40).height, 60)
    }
}
