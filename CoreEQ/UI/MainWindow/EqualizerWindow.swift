import AppKit

/// The main window, with the sound's own undo history behind Edit > Undo.
///
/// `NSWindow` answers Undo and Redo itself, from an undo manager it keeps
/// privately. With SwiftUI content it makes one before it can have a delegate,
/// so `windowWillReturnUndoManager` is not asked, and overriding `undoManager`
/// changes what the views see but not what the menu does: Undo stayed dimmed,
/// and ⌘Z did nothing. So the window answers both commands here.
final class EqualizerWindow: NSWindow {
    var soundUndoManager: UndoManager?

    /// The typing in a field that is being edited, while there is some to undo;
    /// otherwise the sound. Two histories rather than one, so that a value half
    /// typed never ends up between two changes to the sound.
    private func history(_ canAct: (UndoManager) -> Bool) -> UndoManager? {
        if let typing = (firstResponder as? NSText)?.undoManager, canAct(typing) {
            return typing
        }
        return soundUndoManager.flatMap { canAct($0) ? $0 : nil }
    }

    @objc func undo(_ sender: Any?) { history(\.canUndo)?.undo() }
    @objc func redo(_ sender: Any?) { history(\.canRedo)?.redo() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): return history(\.canUndo) != nil
        case #selector(redo(_:)): return history(\.canRedo) != nil
        default: return super.validateMenuItem(menuItem)
        }
    }
}
