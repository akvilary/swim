import Foundation

class Space {
    let id: String
    private(set) var windows: [String: Window] = [:]
    var focused: Window!
    weak var delegate: WindowDelegate?

    init(id: String, delegate: WindowDelegate? = nil) {
        self.id = id
        self.delegate = delegate
    }

    func addWindow(_ name: String, _ window: Window) {
        windows[name] = window
        window.delegate = delegate
    }

    var visibleWindows: [Window] {
        windows.values.filter { $0.visible }
    }

    /// Polls every window's background tasks without redrawing — used
    /// before a key is dispatched so handlers act on the freshest
    /// consumable state.
    func pollWindows() {
        for window in windows.values {
            window.poll()
        }
    }

    func markDirty() {
        for window in windows.values {
            window.dirty = true
        }
    }

    func updateFocusStates() {
        for window in windows.values {
            window.focused = (window === focused) && window.visible
        }
    }

    func update() {
        // Two passes — every window's poll runs before any window's
        // update: a landing consumed by one window's poll is then
        // visible to every window's update in the SAME pass (the
        // search bar mirrors the search window's state; a one-pass
        // interleave would let the bar read pre-poll state whenever
        // dictionary order puts it first). The invariant has one
        // documented exception: `requestRender()` (the delegate
        // funnel) runs a NESTED update pass from inside a poll —
        // landings repaint through it before this pass's renders
        // ship, and the nested pass inherits this split, so the
        // exception is harmless.
        for window in windows.values {
            window.poll()
        }
        for window in windows.values {
            // A zero-area window is squeezed out of the layout — it has
            // nothing to draw; its render math (content rows) must never
            // run. Polling continues: background tasks don't depend on
            // geometry (a squeezed editor still polls LSP).
            if window.visible && window.height > 0 && window.width > 0 {
                window.update()
            }
        }
    }

    func focusable() -> [Window] {
        // A window with zero rows or zero columns is squeezed out of
        // the layout (the panels took its space) — it renders nothing,
        // so focusing it would send keys into the void. The status
        // bar, the tab bar and the search bar are chrome surfaces —
        // never focused: the search bar is a passive MIRROR (keys
        // belong to the search window it projects).
        visibleWindows.filter {
            !($0 is StatusBarWindow) && !($0 is TabBarWindow) && !($0 is SearchBarWindow)
                && $0.height > 0 && $0.width > 0
        }
    }
}

class Spaces {
    private(set) var all: [String: Space] = [:]
    private(set) var current: Space!

    subscript(_ name: String) -> Space? {
        all[name]
    }

    func addSpace(_ space: Space) {
        all[space.id] = space
    }

    func switchTo(_ spaceId: String) {
        current = all[spaceId]
    }

    func markAllDirty() {
        var seen = Set<ObjectIdentifier>()
        for space in all.values {
            for window in space.windows.values {
                let id = ObjectIdentifier(window)
                if !seen.contains(id) {
                    seen.insert(id)
                    window.dirty = true
                }
            }
        }
        current.updateFocusStates()
    }
}
