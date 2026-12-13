import SwimCore

/// An animated wait: while it runs, a spinner advances and the window that
/// shows it repaints, ten times a second. Nothing ticks when nothing
/// waits — an idle editor runs no timer at all.
///
/// One wait, one spinner: a window with two independent waits owns two
/// (the log's listing and its commit diff). The window given to `begin`
/// is the one whose visible face animates — its visibility decides
/// whether a tick paints; that is not always the wait's own owner (the
/// search results' scan is animated by the search bar above them, which
/// stays visible while the results window may be hidden).
@MainActor
final class SpinnerWait {
    private var spinner = Spinner()
    private var ticker: Task<Void, Never>?
    private weak var shownBy: Window?

    /// The glyph for the current frame.
    var glyph: Character { spinner.glyph }

    /// True while the wait runs.
    var isActive: Bool { ticker != nil }

    /// Starts the wait. A begin while it already runs keeps the same
    /// wait: a restarted fetch lands in the one spinner its owner shows.
    func begin(shownBy window: Window) {
        shownBy = window
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                // The wait itself is gone — its owner took it: nothing is
                // left to animate and nobody to end it; the task ends here
                // rather than waking ten times a second for good.
                guard !Task.isCancelled, let self else { return }
                guard let window = self.shownBy, window.visible else { continue }
                self.spinner.tick()
                window.dirty = true
                window.delegate?.requestRender()
            }
        }
    }

    /// Ends the wait.
    func end() {
        ticker?.cancel()
        ticker = nil
    }

    deinit {
        ticker?.cancel()
    }
}
