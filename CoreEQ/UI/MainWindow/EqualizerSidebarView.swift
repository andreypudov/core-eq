import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Sidebar column of the main window: the app mark, the preset list, and the
/// `+` menu and the AutoEQ catalog button in the bar along the bottom.
///
/// Hosted inside an `NSSplitViewItem(sidebarWithViewController:)`, which
/// supplies the sidebar material and the full-height layout that runs it up
/// behind the titlebar. The item's safe area keeps this content clear of the
/// window controls, so the view itself draws no background of its own.
struct EqualizerSidebarView: View {
    @ObservedObject var profileManager: ProfileManager
    @ObservedObject var audioEngine: AudioEngine
    let autoEQStore: AutoEQStore

    /// Requests that the main window present the AutoEQ catalog sheet.
    let openAutoEQBrowser: () -> Void

    /// The catalog's request to show the by-hand guide here. The catalog closes
    /// itself and taps this instead of presenting the guide, because the paste
    /// it starts ends in a preset this list owns.
    @ObservedObject private var autoEQRoute = AutoEQBrowserRoute.shared

    /// Filters the list. Empty means everything, in sections.
    @State private var search = ""

    /// Whether the search field holds the keyboard.
    ///
    /// Tracked so that choosing a preset can hand it back: the click is the end
    /// of the search, and a caret still blinking in the field afterwards claims
    /// the typing continues.
    @FocusState private var searchFieldFocused: Bool

    @State private var renameText = ""
    /// The preset whose name field holds the keyboard. By name, because one field
    /// can be closing while the next opens: a shared flag ended both.
    @FocusState private var focusedRename: String?

    /// Whether the preset list holds the keyboard. Set when a rename is
    /// cancelled: the field takes the focus away with it, and the arrow keys
    /// would do nothing until the list was clicked again.
    @FocusState private var listFocused: Bool

    /// Whether the app mark is under the pointer — its only affordance.
    @State private var isHoveringAppMark = false

    /// Whether the AutoEQ button is under the pointer — the same cue the `+`
    /// gets from AppKit's borderless pop-up, drawn by hand here.
    @State private var isHoveringAutoEQ = false

    /// Preset awaiting delete confirmation.
    @State private var deletionCandidate: String?

    /// Which sheet the sidebar is showing, if any.
    ///
    /// One route rather than a boolean per sheet: the guide, the catalog, and
    /// the import confirmation share a single presentation slot, so no two can
    /// ever be presented in the same run loop — the race three separate
    /// `.sheet` modifiers ran into when one dismissed into another.
    @State private var sheetRoute: SheetRoute?

    /// Set by the guide's Paste button: the clipboard is read once the guide has
    /// fully gone, so its preview never races the guide's dismissal.
    @State private var pasteAfterGuide = false

    /// Set by the catalog's "Import by Hand": the guide opens once the catalog
    /// has gone.
    @State private var showGuideAfterBrowser = false

    /// Error message from a failed file or clipboard import.
    @State private var importErrorMessage: String?
    @State private var exportErrorMessage: String?

    /// A previewed import with nothing to disclose, shown as the quick alert.
    /// A preview that would change the correction goes through `sheetRoute`
    /// instead; the alert is only for the import that has nothing to say.
    @State private var pendingImport: ProfileManager.ImportPreview?

    var body: some View {
        // A plain `VStack` rather than a `List` with safe-area insets: the header
        // is transparent so the sidebar material shows through it, which meant
        // an inset list scrolled its rows *underneath* and made them collide.
        // Stacking gives each piece its own region.
        VStack(alignment: .leading, spacing: 0) {
            appHeader

            Divider()
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

            searchField

            ScrollViewReader { scroll in
                // A standard source list: the arrow keys move through the
                // presets, VoiceOver reads it as a list, and the selection is
                // drawn the way the system draws it in every other sidebar.
                // Selecting a row is choosing that preset, as clicking it was.
                List(selection: selection) {
                    // The user's own first: they are the ones worth finding,
                    // and there are two of them against twenty-two built-ins.
                    if !matches.user.isEmpty {
                        Section("My Presets") {
                            ForEach(matches.user) { presetRow($0) }
                        }
                    }

                    if !matches.builtIn.isEmpty {
                        Section("Built-In") {
                            ForEach(matches.builtIn) { presetRow($0) }
                        }
                    }
                }
                .listStyle(.sidebar)
                .focused($listFocused)
                // The window's sidebar supplies the material, under the header
                // too; the list's own would start at a seam below it.
                .scrollContentBackground(.hidden)
                // Space below the last row, so it isn't pressed against the bar.
                .contentMargins(.bottom, 8, for: .scrollContent)
                .overlay {
                    if matches.user.isEmpty && matches.builtIn.isEmpty {
                        ContentUnavailableView.search(text: search)
                    }
                }
                // Return renames, as it does in Finder. Not while a name is
                // being edited: then Return is the field's, and commits it.
                .onKeyPress(.return) {
                    guard profileManager.profileAwaitingRename == nil, let name = editableSelection
                    else { return .ignored }
                    profileManager.beginRename(of: name)
                    return .handled
                }
                // The Delete key asks first, the same as the menu's Delete.
                .onDeleteCommand {
                    guard !isPresentingModal, let name = editableSelection else { return }
                    deletionCandidate = name
                }
                // Open on the active preset. Without this the list arrives at
                // whatever offset the first layout pass left it at, which for a
                // list taller than the window is the bottom.
                .onAppear { scroll.scrollTo(profileManager.activeProfileName, anchor: .center) }
                // The name is edited in its row, so the row has to be there: not
                // filtered out, and not off screen, where it isn't built.
                .onChange(of: profileManager.profileAwaitingRename) { _, name in
                    guard let name else { return }
                    if !matches.user.contains(where: { $0.name == name }) { search = "" }
                    // Once the list has the row.
                    DispatchQueue.main.async { scroll.scrollTo(name, anchor: .center) }
                }
            }
            .onDrop(of: [.fileURL, .text, .plainText], isTargeted: nil) { providers in
                handleDrop(providers: providers)
            }

            // Full width, as a sidebar's bottom bar is ruled off in AppKit.
            Divider()

            bottomBar
        }
        // Worded the way the system's own confirmations are, because a macOS
        // alert has a fixed, narrow width: "the preset" is already said by the
        // menu it came from, and the shorter title stops wrapping.
        .alert(
            "Delete “\(deletionCandidate ?? "")”?", isPresented: deletionAlertPresented
        ) {
            // Not the destructive role, which leaves Return unassigned: that is
            // for a loss nobody asked for. This one was chosen a moment ago, so
            // it is the default button, as Empty Trash is in Finder's alert.
            Button("Delete") {
                if let name = deletionCandidate { profileManager.deleteProfile(named: name) }
                deletionCandidate = nil
            }
            Button("Cancel", role: .cancel) { deletionCandidate = nil }
        } message: {
            Text("You can’t undo this action.")
        }
        .alert(
            "Couldn’t Import Preset",
            isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )
        ) {
            // No cancel role: it would trade Return for Escape.
            Button("OK") { importErrorMessage = nil }
        } message: {
            Text(importErrorMessage ?? "")
        }
        .alert(
            "Import Preset?",
            isPresented: Binding(
                get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } })
        ) {
            Button("Import") {
                if let preview = pendingImport { _ = profileManager.commitImport(preview) }
                pendingImport = nil
            }
            Button("Cancel", role: .cancel) { pendingImport = nil }
        } message: {
            if let preview = pendingImport {
                Text(ImportSummary.message(for: preview))
            }
        }
        .alert(
            "Couldn’t Export Preset",
            isPresented: Binding(
                get: { exportErrorMessage != nil }, set: { if !$0 { exportErrorMessage = nil } })
        ) {
            Button("OK") { exportErrorMessage = nil }
        } message: {
            Text(exportErrorMessage ?? "")
        }
        // The sidebar's one sheet. The guide's paste and the catalog's "import
        // by hand" both hand off through `sheetDidDismiss`, so a paste that
        // needs confirming opens the import sheet only after the guide is gone.
        .sheet(item: $sheetRoute, onDismiss: sheetDidDismiss) { route in
            switch route {
            case .autoEQGuide:
                AutoEQGuideSheet {
                    pasteAfterGuide = true
                    sheetRoute = nil
                }

            case .autoEQBrowser:
                AutoEQBrowserView(
                    store: autoEQStore,
                    profileManager: profileManager,
                    audioEngine: audioEngine,
                    onClose: { sheetRoute = nil },
                    onImportByHand: {
                        showGuideAfterBrowser = true
                        sheetRoute = nil
                    }
                )

            case .importConfirmation(let preview):
                ImportConfirmationSheet(
                    preview: preview,
                    onConfirm: { choice in
                        _ = profileManager.commitImport(preview, choice: choice)
                        sheetRoute = nil
                    },
                    onCancel: { sheetRoute = nil }
                )
            }
        }
        .onChange(of: autoEQRoute.request) { _, _ in requestCatalog() }
        .onReceive(EqualizerCommandCenter.shared.willPerform) { commitRename() }
        .onReceive(EqualizerCommandCenter.shared.requests) { perform($0) }
        // A preset created outside the sidebar arrives as a rename request; seed
        // the field with the generated name so typing replaces it.
        .onChange(of: profileManager.profileAwaitingRename) { _, name in
            if let name { renameText = name }
        }
        // ⌘V offers the clipboard import, but only when no text editor holds
        // the focus — a hidden `keyboardShortcut` here used to swallow ⌘V for
        // the whole window. See `ClipboardPasteCommand`.
        .background {
            ClipboardPasteCommand(isEnabled: !isPresentingModal) {
                previewClipboard()
            }
        }
    }

    /// True while a dialog or sheet is up, so ⌘V cannot open a second one behind
    /// it. The catalog is a sheet, so clipboard commands stay with it until
    /// the user returns to the main window.
    private var isPresentingModal: Bool {
        pendingImport != nil || sheetRoute != nil || deletionCandidate != nil
            || importErrorMessage != nil || exportErrorMessage != nil
    }

    /// App mark and name — an identity block that is also the way into About.
    ///
    /// Clicking an app's identity to see the app's identity is coherent, and
    /// unlike a link out to a web page it never takes anyone out of the app. It
    /// is a shortcut rather than the only route — the gear in the header reaches
    /// the same window — so it costs nothing if it is never found, which is what
    /// makes a hidden affordance acceptable here.
    ///
    /// At rest it is not a button: no border, no chevron, nothing claiming to be
    /// pressable. The hover wash and the pointing hand are the whole cue, which
    /// is what a Mac gives for something clickable that is not shaped like a
    /// control.
    private var appHeader: some View {
        Button {
            SettingsOpener.shared.open(tab: .about)
        } label: {
            HStack(spacing: 10) {
                AppMark()
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text("CoreEQ")
                        .font(Theme.Font.heading)
                    // States what CoreEQ does that Music.app's equalizer doesn't:
                    // it shapes every application's output, not one player's.
                    Text("System-wide equalizer")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHoveringAppMark ? Color.primary.opacity(0.07) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHoveringAppMark = $0 }
        .animation(.easeOut(duration: 0.12), value: isHoveringAppMark)
        .accessibilityLabel("About CoreEQ")
        .help("About CoreEQ")
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(Theme.Font.label)
                .foregroundStyle(.secondary)

            TextField("Search", text: $search)
                .textFieldStyle(.plain)
                // The same 13 pt the preset rows are set in: the field states
                // what the list below it is showing, so the two should read as
                // one control, and System Settings sizes its own sidebar search
                // to its rows the same way.
                .font(Theme.Font.body)
                .focused($searchFieldFocused)
                // Escape leaves the search as it was found.
                .onExitCommand {
                    search = ""
                    searchFieldFocused = false
                }

            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Theme.Font.secondary)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var matches: (user: [EQProfile], builtIn: [EQProfile]) {
        profileManager.profiles(matching: search)
    }

    /// The list's selection, which is the active preset.
    ///
    /// Choosing a row ends any search, the way a click on a result does: a caret
    /// still blinking in the field afterwards would claim the typing continues.
    /// A name left open in another row is committed first, as a click elsewhere
    /// commits Finder's.
    private var selection: Binding<String?> {
        Binding(
            get: { profileManager.activeProfileName },
            set: { name in
                // ⌘-click can clear a list's selection; there is always an
                // active preset, so that changes nothing.
                guard let name, name != profileManager.activeProfileName else { return }
                if profileManager.profileAwaitingRename != nil { commitRename() }
                searchFieldFocused = false
                profileManager.setActiveProfile(name: name)
            }
        )
    }

    /// The preset the list's own keys act on: the selected one, if it is the
    /// user's and a search hasn't hidden it. A key must not rename or delete
    /// what isn't on screen.
    private var editableSelection: String? {
        matches.user.first { $0.name == profileManager.activeProfileName }?.name
    }

    /// One preset row: its name, or the field that renames it, and the dot for
    /// unsaved changes.
    private func presetRow(_ profile: EQProfile) -> some View {
        let hasUnsavedEdits = profileManager.hasUnsavedEdits(profile.name)
        let isRenaming = profileManager.profileAwaitingRename == profile.name

        return HStack(spacing: 6) {
            if isRenaming {
                TextField("Preset name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .focused($focusedRename, equals: profile.name)
                    .onSubmit { commitRename() }
                    .onExitCommand {
                        profileManager.profileAwaitingRename = nil
                        listFocused = true
                    }
                    .onAppear { focusedRename = profile.name }
                    // Clicking anywhere outside the field commits, the way
                    // Finder's inline rename does.
                    .onChange(of: focusedRename) { previous, _ in
                        if previous == profile.name,
                            profileManager.profileAwaitingRename == profile.name
                        {
                            commitRename()
                        }
                    }
            } else {
                Text(profile.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                // Unsaved changes as a dot rather than a word — the same mark
                // TextEdit puts in its close button. On every row that has them,
                // playing or not: choosing that preset brings them back.
                //
                // The only badge on the row. Which preset is active is said by
                // the selection, the way every source list on the Mac says it.
                if hasUnsavedEdits {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
            }
        }
        .tag(profile.name)
        .id(profile.name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(profile.displayName)
        .accessibilityValue(
            hasUnsavedEdits
                ? String(
                    localized: "Edited", comment: "Preset row, for VoiceOver: has unsaved changes")
                : ""
        )
        // What a built-in is for, on hover. A user's own preset has no line: its
        // name is the only description it was given.
        .help(profile.isBuiltIn ? BuiltInProfiles.descriptions[profile.name] ?? "" : "")
        .accessibilityHint(
            profile.isBuiltIn ? BuiltInProfiles.descriptions[profile.name] ?? "" : ""
        )
        .contextMenu { presetActions(for: profile.name) }
    }

    /// The actions that belong to one preset, on its row's context menu.
    ///
    /// Creating, importing, and pasting live in the bar beneath the list, which
    /// is where they act on the library rather than on a row; a right
    /// click on a preset is about that preset, so this menu holds only what
    /// reads or writes it.
    @ViewBuilder
    private func presetActions(for name: String) -> some View {
        let isEditable = profileManager.canEditProfile(named: name)
        let isActive = name == profileManager.activeProfileName

        Button("Rename") { profileManager.beginRename(of: name) }
            .disabled(!isEditable)

        Button("Duplicate") { profileManager.duplicateProfile(named: name) }

        Divider()

        Button("Save Changes") { profileManager.saveChangesToActiveProfile() }
            .disabled(!isEditable || !isActive || !profileManager.isModified)

        Button("Reset to Preset") { profileManager.resetToActiveProfile() }
            .disabled(!isActive || !profileManager.isModified)

        Divider()

        Menu("Export Preset") {
            Button("EqualizerAPO…") {
                showExportDialog(for: name, format: .equalizerAPO)
            }
            Button("CoreEQ…") {
                showExportDialog(for: name, format: .coreEQJSON)
            }
        }

        Divider()

        Button("Delete", role: .destructive) { deletionCandidate = name }
            .disabled(!isEditable)
    }

    // MARK: - Preset actions

    /// Runs a command chosen in the menu bar, on the active preset.
    private func perform(_ request: EqualizerCommandCenter.Request) {
        guard !isPresentingModal else { return }
        let active = profileManager.activeProfileName
        switch request {
        case .browseAutoEQ: openAutoEQBrowser()
        case .importPreset: showImportDialog()
        case .pastePreset: previewClipboard()
        case .exportEqualizerAPO: showExportDialog(for: active, format: .equalizerAPO)
        case .exportCoreEQ: showExportDialog(for: active, format: .coreEQJSON)
        case .delete: deletionCandidate = active
        }
    }

    private enum PresetExportFormat {
        case equalizerAPO
        case coreEQJSON
    }

    private func commitRename() {
        guard let name = profileManager.profileAwaitingRename else { return }
        profileManager.profileAwaitingRename = nil
        profileManager.renameProfile(named: name, to: renameText)
    }

    private func showImportDialog() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Preset", comment: "Open panel title")
        panel.message = String(
            localized: "Choose an EqualizerAPO (.txt) or CoreEQ (.coreeq, .json) preset file.",
            comment: "Open panel message")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsOtherFileTypes = true

        var types: [UTType] = [.text, .plainText, .utf8PlainText, .json]
        if let txtType = UTType(filenameExtension: "txt") { types.append(txtType) }
        if let coreeqType = UTType(filenameExtension: "coreeq") { types.append(coreeqType) }
        panel.allowedContentTypes = Array(Set(types))

        present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            previewFile(at: url)
        }
    }

    private func showExportDialog(for name: String, format: PresetExportFormat = .equalizerAPO) {
        let content: String
        let filename: String
        let allowedTypes: [UTType]
        switch format {
        case .equalizerAPO:
            do {
                content = try profileManager.exportProfileToEqualizerAPO(named: name)
            } catch {
                exportErrorMessage = error.localizedDescription
                return
            }
            filename = "\(name).txt"
            var types: [UTType] = [.text, .plainText, .utf8PlainText]
            if let txtType = UTType(filenameExtension: "txt") { types.append(txtType) }
            allowedTypes = Array(Set(types))
        case .coreEQJSON:
            do {
                content = try profileManager.exportProfileToJSON(named: name)
            } catch {
                exportErrorMessage = error.localizedDescription
                return
            }
            filename = "\(name).coreeq"
            var types: [UTType] = [.json, .text, .plainText]
            if let coreeqType = UTType(filenameExtension: "coreeq") { types.append(coreeqType) }
            allowedTypes = Array(Set(types))
        }

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Preset", comment: "Save panel title")
        panel.nameFieldStringValue = filename
        panel.allowedContentTypes = allowedTypes
        panel.allowsOtherFileTypes = true

        present(panel) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                exportErrorMessage = error.localizedDescription
            }
        }
    }

    /// Shows an open or save panel as a sheet on the main window, or on its own
    /// when there is no window to attach it to.
    private func present(
        _ panel: NSSavePanel,
        then handler: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        AppActivation.activate()
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in previewFile(at: url) }
                }
                return true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text else { return }
                    Task { @MainActor in
                        // Some sources drag a file as its path or URL in plain
                        // text. That is a file drop, and a file that cannot be
                        // read reports why — rather than falling through and
                        // parsing the path itself as a preset.
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let url = URL(string: trimmed), url.isFileURL {
                            previewFile(at: url)
                        } else if FileManager.default.fileExists(atPath: trimmed) {
                            previewFile(at: URL(fileURLWithPath: trimmed))
                        } else {
                            previewText(text)
                        }
                    }
                }
                return true
            }
        }
        return false
    }

    // The view's only part in an import is reading the clipboard or naming the
    // file; parsing, naming, and adding all live in `ProfileManager`.

    private func previewFile(at url: URL) {
        do {
            present(
                try profileManager.previewImport(fileAt: url, sampleRate: audioEngine.sampleRate))
        } catch {
            importErrorMessage = error.localizedDescription
        }
    }

    private func previewText(_ text: String) {
        do {
            present(
                try profileManager.previewImport(text: text, sampleRate: audioEngine.sampleRate))
        } catch {
            importErrorMessage = error.localizedDescription
        }
    }

    /// Sends a preview to the surface that fits it: the quick alert when the
    /// import changes nothing, the disclosure sheet when it does. Both commit
    /// only after the user agrees.
    private func present(_ preview: ProfileManager.ImportPreview) {
        if preview.requiresConfirmation {
            sheetRoute = .importConfirmation(preview)
        } else {
            pendingImport = preview
        }
    }

    /// Opens the catalog for the app's route request, unless a sheet is already
    /// up — a request while one is presenting waits rather than replacing it.
    private func requestCatalog() {
        guard sheetRoute == nil else { return }
        sheetRoute = .autoEQBrowser
    }

    private func previewClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            importErrorMessage = String(
                localized: "The clipboard doesn’t contain a preset.",
                comment: "Paste Preset error message")
            return
        }
        previewText(text)
    }

    // MARK: - Bottom bar

    /// The bar under the list, holding what acts on the library rather than on
    /// one preset — the place Xcode's navigator and Reminders' sidebar keep
    /// their `+`.
    ///
    /// A borderless pull-down, so it is a real `NSPopUpButton` drawn the way
    /// AppKit draws one in a sidebar: a plain glyph, no bezel, no chevron.
    /// Deleting stays on the row's context menu, where the confirmation names
    /// the preset it removes. The AutoEQ catalog button sits at the other end,
    /// and the catalog is in the `+` menu too.
    private var bottomBar: some View {
        HStack(spacing: 0) {
            Menu {
                Button("New Preset") {
                    profileManager.addProfile()
                }

                // Also here, not only on the AutoEq button: this menu is where
                // someone looks for a new preset, and a correction from the
                // catalog is one. Making one comes first; bringing in one that
                // already exists, below the divider.
                Button("Browse AutoEq Catalog…") { openAutoEQBrowser() }

                Divider()

                Button("Import Preset…") { showImportDialog() }

                // No key equivalent here: ⌘V is owned by `ClipboardPasteCommand`
                // so that it can defer to text editing. The hint lives in the
                // tooltip instead.
                Button("Paste Preset") { previewClipboard() }
                    .help("Paste a preset from the clipboard (⌘V)")
            } label: {
                // No font or colour here: AppKit draws a borderless pop-up's
                // image itself and ignores both, which is the point of using it.
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Add Preset")
            .help("Create, find, or import a preset")

            Spacer(minLength: 0)

            // The same kind of borderless control as the `+`, so both read as
            // the bar's chrome and neither outshouts the list. A button rather
            // than a menu: AutoEQ now has one way in — the catalog sheet —
            // and the guide to autoeq.app's optimizer lives inside it.
            Button {
                openAutoEQBrowser()
            } label: {
                Label("AutoEq", systemImage: "waveform.badge.magnifyingglass")
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // A borderless control says it is one by lighting up under the
            // pointer; AppKit does that for the `+`, so it is drawn here.
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHoveringAutoEQ ? Color.primary.opacity(0.07) : Color.clear)
            )
            .onHover { isHoveringAutoEQ = $0 }
            .animation(.easeOut(duration: 0.12), value: isHoveringAutoEQ)
            .fixedSize()
            .accessibilityLabel("Browse AutoEq Catalog")
            .help("Browse AutoEq headphone corrections")
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    // MARK: - Sheets

    /// The one sheet the sidebar can have up, named so a single `.sheet(item:)`
    /// presents whichever is current.
    private enum SheetRoute: Identifiable {
        case autoEQGuide
        case autoEQBrowser
        case importConfirmation(ProfileManager.ImportPreview)

        var id: String {
            switch self {
            case .autoEQGuide: return "autoEQGuide"
            case .autoEQBrowser: return "autoEQBrowser"
            case .importConfirmation(let preview): return "importConfirmation-\(preview.id)"
            }
        }
    }

    /// Runs when a sheet is fully gone. The two hand-offs — the guide's paste,
    /// and the catalog's "import by hand" — are deferred to the next turn of the
    /// main run loop here, so the next sheet is never asked for while the last
    /// one is still dismissing.
    private func sheetDidDismiss() {
        if pasteAfterGuide {
            pasteAfterGuide = false
            Task { @MainActor in previewClipboard() }
            return
        }
        if showGuideAfterBrowser {
            showGuideAfterBrowser = false
            Task { @MainActor in sheetRoute = .autoEQGuide }
        }
    }

    // MARK: - Bindings

    private var deletionAlertPresented: Binding<Bool> {
        Binding(
            get: { deletionCandidate != nil },
            set: { if !$0 { deletionCandidate = nil } }
        )
    }
}
