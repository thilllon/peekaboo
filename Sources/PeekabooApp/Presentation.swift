import AppKit

/// How the app puts its windows on screen.
///
/// `.interactive` is the app: a window comes to the front and becomes key, and the app activates.
///
/// `.headless` is for tests, which drive real windows (renderer, pipeline, folder watcher): a window is ordered in, so
/// it renders and `isVisible` holds, but it stays transparent, click-through, behind other windows and off every
/// screen; it never becomes key and the app never activates. A test run therefore never shows a window or takes the
/// keyboard focus (tests also set the `.prohibited` activation policy). The window is never visible
/// (`occlusionState`), so it behaves as a hidden one: an animation does not start playing on its own. Instant full
/// screen keeps the window off screen at the screen's size; native full screen, which takes a Space on a screen, is
/// skipped. Nor does a viewer hear of the system's memory pressure, which drops what is cached: what a test finds does not
/// depend on how busy the Mac is (#268).
///
/// A stored value, not an environment lookup: the launch path pays one comparison per order-in.
enum Presentation {
    case interactive
    case headless
}

extension NSWindow {
    /// `.headless`: order the window in out of sight. Its class must not constrain its frame to a screen (AppKit moves
    /// a titled window back onto one when it is ordered in): `staysOffScreen` of `ViewerWindow` and `SettingsWindow`.
    func orderInOutOfSight() {
        alphaValue = 0
        ignoresMouseEvents = true
        setFrameOrigin(Self.offScreenOrigin(for: frame.size))
        orderBack(nil)
    }

    /// `.headless`, from creation on: whenever the window moves, put it back where it is parked (`offScreenOrigin`).
    /// AppKit adjusts ordered-in titled windows to the screens when the app's presentation options change (instant full
    /// screen hides the menu bar and the Dock, then shows them again), without asking `constrainFrameRect`: it moves
    /// such a window onto the main screen, and with a display above the main one to a place off every screen but not
    /// where it was parked (#111). Returns the observer, for `NotificationCenter.removeObserver`.
    func keepOffScreen() -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: nil) { [weak self] _ in
            guard let self else { return }
            let parked = Self.offScreenOrigin(for: self.frame.size)
            if self.frame.origin != parked { self.setFrameOrigin(parked) }
        }
    }

    /// Bottom-left corner of a frame of `size` that is off every screen, whatever the displays' arrangement: left of
    /// the union of their frames, level with its bottom. Whole points, so that the frame AppKit sets is this origin.
    static func offScreenOrigin(for size: NSSize) -> NSPoint {
        let screens = NSScreen.screens.reduce(NSRect.zero) { $0.union($1.frame) }
        return NSPoint(x: (screens.minX - size.width - 1000).rounded(.down), y: screens.minY.rounded(.down))
    }
}
