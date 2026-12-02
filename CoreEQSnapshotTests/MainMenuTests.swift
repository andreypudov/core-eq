import AppKit
import SwiftUI
import Testing

@testable import CoreEQ

extension SnapshotTests {
    /// The menu bar the main window brings with it, read from the running app:
    /// SwiftUI builds it, and replacing one of its groups drops whatever else
    /// the system keeps there.
    @MainActor
    @Suite
    struct MainMenuTests {
        /// By key rather than by title, so it holds in every language.
        @Test(arguments: ["n", "o", "s", "d", "w", "z", "1", "2", ",", "q"])
        func everyCommandIsInTheMenuBarOnce(key: String) throws {
            let menu = try #require(NSApp.mainMenu)
            let matches = items(in: menu).filter {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command
            }
            #expect(matches.count == 1, "⌘\(key): \(matches.map(\.title))")
        }

        /// What Edit > Undo and Redo do in the window, with its real content:
        /// SwiftUI is what got in the way. See `EqualizerWindow`.
        @Test func theWindowUndoesTheSound() throws {
            let fixtures = Fixtures()
            let window = EqualizerWindow(
                contentViewController: NSHostingController(
                    rootView: EqualizerDetailView(
                        profileManager: fixtures.manager,
                        audioEngine: fixtures.engine,
                        spectrum: fixtures.spectrum,
                        outputs: fixtures.outputs
                    )
                    .defaultAppStorage(fixtures.viewDefaults)))
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.soundUndoManager = fixtures.manager.undoManager

            let commands = items(in: try #require(NSApp.mainMenu))
            let undo = try #require(
                commands.first { $0.action == #selector(EqualizerWindow.undo(_:)) })
            let redo = try #require(
                commands.first { $0.action == #selector(EqualizerWindow.redo(_:)) })
            #expect(!window.validateMenuItem(undo))

            let saved = fixtures.manager.currentFilters
            fixtures.manager.setGain(6, forBandAt: 9)
            let edited = fixtures.manager.currentFilters
            // Two changes in one turn of the run loop are still two steps.
            fixtures.manager.setGain(6, forBandAt: 8)

            #expect(window.validateMenuItem(undo))
            window.tryToPerform(try #require(undo.action), with: undo)
            #expect(fixtures.manager.currentFilters == edited)
            window.tryToPerform(try #require(undo.action), with: undo)
            #expect(fixtures.manager.currentFilters == saved)

            #expect(window.validateMenuItem(redo))
            window.tryToPerform(try #require(redo.action), with: redo)
            #expect(fixtures.manager.currentFilters == edited)
        }

        private func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            return menu.items.flatMap { item in
                [item] + (item.submenu.map { items(in: $0) } ?? [])
            }
        }
    }
}
