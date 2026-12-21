import AppKit
import SwiftUI
import Testing

@testable import CoreEQ

extension SnapshotTests {
    /// The sidebar's list worked by key events, in a window that is never
    /// shown.
    @MainActor
    @Suite
    struct PresetListKeyboardTests {
        private enum Key: UInt16 {
            case up = 126
            case down = 125
            case returnKey = 36
            case escape = 53
            case delete = 51

            var characters: String {
                switch self {
                case .up: "\u{F700}"
                case .down: "\u{F701}"
                case .returnKey: "\r"
                case .escape: "\u{1B}"
                case .delete: "\u{7F}"
                }
            }
        }

        /// Controls ignore some keys in a window that isn't key.
        private final class KeyWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            override var isMainWindow: Bool { true }
        }

        private let manager: ProfileManager
        private let window: NSWindow
        private let list: NSTableView

        /// Opens on `Mine`, the user's one preset, with the list focused.
        init() async throws {
            let fixtures = Fixtures()
            manager = fixtures.manager
            manager.addProfile(named: "Mine")
            manager.profileAwaitingRename = nil

            window = KeyWindow(
                contentRect: CGRect(x: 0, y: 0, width: 240, height: 760),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(
                rootView: EqualizerSidebarView(
                    profileManager: manager, audioEngine: fixtures.engine,
                    autoEQStore: AutoEQStore(), openAutoEQBrowser: {}
                )
                .defaultAppStorage(fixtures.viewDefaults))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            list = try #require(Self.first(NSTableView.self, in: host))
            await focusList()
        }

        @Test func arrowsPlayEachPreset() async {
            defer { window.close() }
            press(.down)
            #expect(await eventually { manager.activeProfileName == "Flat" })
            press(.down)
            #expect(await eventually { manager.activeProfileName == "Acoustic" })
            press(.up)
            #expect(await eventually { manager.activeProfileName == "Flat" })
        }

        @Test func returnRenamesAndEscapeGivesTheListBackTheKeyboard() async {
            defer { window.close() }
            press(.returnKey)
            #expect(await eventually { manager.profileAwaitingRename == "Mine" })
            #expect(await eventually { window.firstResponder is NSTextView })
            await focusSettles()
            press(.escape)
            #expect(await eventually { manager.profileAwaitingRename == nil })
            #expect(await eventually { window.firstResponder === list })
        }

        @Test func deleteAsksAndReturnConfirms() async throws {
            defer { window.close() }
            press(.delete)
            #expect(await eventually { window.attachedSheet != nil })
            #expect(manager.profiles.contains { $0.name == "Mine" })
            // The sheet takes keys once it has finished arriving.
            try await Task.sleep(for: .milliseconds(500))
            let alert = try #require(window.attachedSheet)
            press(.returnKey, in: alert)
            #expect(await eventually { !manager.profiles.contains { $0.name == "Mine" } })
        }

        @Test func builtInsAreNeitherRenamedNorDeleted() async throws {
            defer { window.close() }
            manager.setActiveProfile(name: "Rock")
            try await expectNothingToEdit()
        }

        /// `Mine` is still playing, but no longer in the list.
        @Test func aPresetHiddenByASearchIsLeftAlone() async throws {
            defer { window.close() }
            let field = try #require(
                Self.first(NSTextField.self, in: window.contentView!) {
                    $0.isEditable
                })
            window.makeFirstResponder(field)
            let editor = try #require(window.firstResponder as? NSTextView)
            let rows = list.numberOfRows
            editor.insertText("z", replacementRange: editor.selectedRange())
            #expect(await eventually { list.numberOfRows < rows })
            await focusList()
            try await expectNothingToEdit()
        }

        // MARK: - Helpers

        private func expectNothingToEdit(
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            press(.returnKey)
            press(.delete)
            try await Task.sleep(for: .milliseconds(500))
            #expect(manager.profileAwaitingRename == nil, sourceLocation: sourceLocation)
            #expect(window.attachedSheet == nil, sourceLocation: sourceLocation)
        }

        private func focusList() async {
            window.makeFirstResponder(list)
            await focusSettles()
        }

        /// SwiftUI learns of the focus after AppKit has moved it, and drops a
        /// key that comes in between.
        private func focusSettles() async {
            try? await Task.sleep(for: .milliseconds(300))
        }

        private func press(_ key: Key, in target: NSWindow? = nil) {
            let target = target ?? window
            let isArrow = key == .up || key == .down
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero,
                modifierFlags: isArrow ? [.function, .numericPad] : [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, characters: key.characters,
                charactersIgnoringModifiers: key.characters, isARepeat: false,
                keyCode: key.rawValue)!
            target.sendEvent(event)
        }

        private func eventually(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        private static func first<V: NSView>(
            _ type: V.Type, in view: NSView, where matches: (V) -> Bool = { _ in true }
        ) -> V? {
            if let view = view as? V, matches(view) { return view }
            for child in view.subviews {
                if let found = first(type, in: child, where: matches) { return found }
            }
            return nil
        }
    }
}
