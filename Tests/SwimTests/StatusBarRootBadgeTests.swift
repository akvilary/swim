import Testing
@testable import Swim

/// The root badge — the elevated session's one persistent signal: a
/// red group leading the status bar's right block. The flag is set
/// once by Application (from the session bootstrap's detection) and
/// never per-frame — the elevation state cannot change mid-session.
@MainActor
struct StatusBarRootBadgeTests {

    private func makeBar(root: Bool, width: Int = 60) -> StatusBarWindow {
        let bar = StatusBarWindow()
        bar.resize(x: 0, y: 0, width: width, height: 1)
        bar.isRootSession = root
        bar.update()
        return bar
    }

    private func rowText(_ bar: StatusBarWindow) -> String {
        String((0..<bar.width).map { bar.getCell(0, $0).char })
    }

    @Test func badgeLeadsTheRightBlockWhenRoot() {
        let bar = makeBar(root: true)
        let text = rowText(bar)
        #expect(text.contains("root"), "the badge must render")
        #expect(text.contains("root utf-8"), "the badge leads the right block's groups")
        if let range = text.range(of: "root") {
            let col = text.distance(from: text.startIndex, to: range.lowerBound)
            #expect(bar.getCell(0, col).fg == Theme.red,
                    "warning-grade color, the error family")
        } else {
            Issue.record("badge missing — cannot check its color")
        }
    }

    @Test func noBadgeWithoutElevation() {
        let bar = makeBar(root: false)
        #expect(!rowText(bar).contains("root"))
    }

    @Test func badgeDoesNotDisturbTheRightBlock() {
        // The block stays complete with the badge in front: the
        // cursor position and percentage survive on a normal width.
        let bar = makeBar(root: true)
        let text = rowText(bar)
        #expect(text.contains("utf-8"))
        #expect(text.contains("1:1"))
        #expect(text.contains("100%"))
    }
}
