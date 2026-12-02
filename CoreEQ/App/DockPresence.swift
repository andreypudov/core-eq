import AppKit

/// Whether CoreEQ is a menu bar app or, while its window is open, an ordinary
/// one.
///
/// CoreEQ launches as an accessory (`LSUIElement`): an icon at the right of the
/// menu bar and nothing else. That is right for an equalizer nobody is looking
/// at, and wrong for an editor, which needs an Edit menu to undo in and ⌘Tab to
/// come back to. macOS gives an app a menu bar and a Dock icon together or not
/// at all, so both come with the main window and go with it.
///
/// The Settings window on its own does not count: it is a minute's visit from
/// the status menu, with nothing in it to undo.
@MainActor
enum DockPresence {

    /// Before the window is brought forward: activation gives the menu bar to
    /// whatever kind of app CoreEQ is at that moment.
    static func show() {
        guard NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
    }

    /// Once the main window has closed.
    ///
    /// Becoming an accessory again puts the app's other windows behind whatever
    /// comes forward, so one that is still open is brought back.
    static func hide(keeping remaining: NSWindow?) {
        guard NSApp.activationPolicy() != .accessory else { return }
        NSApp.setActivationPolicy(.accessory)
        if let remaining { AppActivation.bringForward(remaining) }
    }
}
