import Combine
import SwiftUI

/// What the menu bar can do to the main window's presets.
///
/// The menu bar belongs to the SwiftUI scene and the window to the app delegate,
/// so neither can be handed the other. This is what they share: whether each
/// command applies right now, and the way to run it.
///
/// Published as a few flags rather than by observing the manager, which changes
/// on every step of a slider drag and would have the menus rebuilt with it.
@MainActor
final class EqualizerCommandCenter: ObservableObject {
    static let shared = EqualizerCommandCenter()

    struct Availability: Equatable {
        /// The main window has the keyboard. Every command acts on what it
        /// shows, so behind Settings or under a sheet there is nothing to act on.
        var isWindowKey = false
        var isModified = false
        /// The active preset is the user's own.
        var isEditable = false
    }

    /// Commands that open something in the window, so the sidebar runs them.
    enum Request {
        case browseAutoEQ, importPreset, pastePreset, exportEqualizerAPO, exportCoreEQ, delete
    }

    @Published private(set) var availability = Availability()
    /// What the sidebar listens to. Sent by `send`.
    let requests = PassthroughSubject<Request, Never>()
    /// Sent before every command, for the sidebar to finish a rename in progress.
    /// Clicking elsewhere in the window does that; a menu item doesn't, and ⌘N
    /// threw away the name being typed.
    let willPerform = PassthroughSubject<Void, Never>()

    private var manager: ProfileManager?
    private var cancellable: AnyCancellable?

    /// Called once, by whoever owns the manager.
    func follow(_ manager: ProfileManager) {
        self.manager = manager
        // On the next turn: `objectWillChange` comes before the change.
        cancellable = manager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
        refresh()
    }

    func setWindowKey(_ isKey: Bool) {
        guard availability.isWindowKey != isKey else { return }
        availability.isWindowKey = isKey
    }

    private func refresh() {
        guard let manager else { return }
        var next = availability
        next.isModified = manager.isModified
        next.isEditable = manager.canEditProfile(named: manager.activeProfileName)
        if next != availability { availability = next }
    }

    func send(_ request: Request) {
        willPerform.send()
        requests.send(request)
    }

    func newPreset() { perform { $0.addProfile() } }
    func save() { perform { $0.saveChangesToActiveProfile() } }
    func revert() { perform { $0.resetToActiveProfile() } }
    func duplicate() { perform { $0.duplicateProfile(named: $0.activeProfileName) } }
    func rename() { perform { $0.beginRename(of: $0.activeProfileName) } }

    private func perform(_ command: (ProfileManager) -> Void) {
        guard let manager else { return }
        willPerform.send()
        command(manager)
    }
}

/// CoreEQ's own items in the menu bar, which shows while the main window is open.
///
/// Presets are CoreEQ's documents, so they are in File, where a Mac app keeps
/// what it creates, saves, and exports. Undo and Redo are the system's items:
/// they reach `ProfileManager.undoManager` through `EqualizerWindow`.
struct EqualizerCommands: Commands {
    @ObservedObject private var center = EqualizerCommandCenter.shared
    /// The same stored value as the tabs in the window, so either moves both.
    @AppStorage(EqualizerDetailView.EditorTab.storageKey)
    private var tab: EqualizerDetailView.EditorTab = .graphic

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About CoreEQ") { SettingsOpener.shared.open(tab: .about) }
        }

        // In place of the system's item, which reopens the tab used last: after
        // About, that was About again. Settings means General here, as it does
        // from the gear and the status menu.
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsOpener.shared.open(tab: .general) }
                .keyboardShortcut(",")
        }

        CommandGroup(replacing: .newItem) {
            Group {
                Button("New Preset") { center.newPreset() }
                    .keyboardShortcut("n")
                Button("Browse AutoEq Catalog…") { center.send(.browseAutoEQ) }
            }
            .disabled(!center.availability.isWindowKey)
        }

        // The active preset, then moving presets in and out, then Delete away
        // from both. Before the system's group rather than in place of it: that
        // one holds Close, which is last because it closes the window, not the
        // preset.
        CommandGroup(before: .saveItem) {
            let state = center.availability

            Group {
                Button("Save Changes") { center.save() }
                    .keyboardShortcut("s")
                    .disabled(!state.isEditable || !state.isModified)
                Button("Duplicate") { center.duplicate() }
                    .keyboardShortcut("d")
                Button("Rename") { center.rename() }
                    .disabled(!state.isEditable)
                Button("Revert") { center.revert() }
                    .disabled(!state.isModified)

                Divider()

                Button("Import Preset…") { center.send(.importPreset) }
                    .keyboardShortcut("o")
                // No ⌘V: `ClipboardPasteCommand` owns it, so that it can leave
                // it to a text field that is being edited.
                Button("Paste Preset") { center.send(.pastePreset) }
                Menu("Export Preset") {
                    Button("EqualizerAPO…") { center.send(.exportEqualizerAPO) }
                    Button("CoreEQ…") { center.send(.exportCoreEQ) }
                }

                Divider()

                Button("Delete") { center.send(.delete) }
                    .disabled(!state.isEditable)

                Divider()
            }
            .disabled(!state.isWindowKey)
        }

        CommandGroup(before: .toolbar) {
            Picker("Editor", selection: $tab) {
                Text("Graphic").tag(EqualizerDetailView.EditorTab.graphic)
                    .keyboardShortcut("1")
                Text("Parametric").tag(EqualizerDetailView.EditorTab.parametric)
                    .keyboardShortcut("2")
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(!center.availability.isWindowKey)
        }

        // The system's item opens a help book, and CoreEQ has none: it would say
        // that help isn't available.
        CommandGroup(replacing: .help) {
            Link("Source Code", destination: AboutSettingsView.repository)
            Link("Release Notes", destination: AboutSettingsView.releases)
        }
    }
}
