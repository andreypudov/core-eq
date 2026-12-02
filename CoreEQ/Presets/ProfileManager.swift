import Combine
import Foundation

/// Holds the built-in profiles, any presets the user created, the active
/// selection, and the working chain (the active profile plus any edits since).
/// Persists the selection, the user presets, and the working chain through
/// `SettingsStore` and restores them on launch.
///
/// The chain is kept normalised — see `FilterChain` — so the slider strip is
/// always exactly eleven controls that index straight into the array, no matter
/// what the user has added.
///
/// What this class does *not* hold: the preset collection is `PresetLibrary`,
/// chain arithmetic is `FilterChain`, and what a stored device slot means is
/// `DeviceEQState.resolved(against:)`. What is left here is orchestration —
/// deciding when things happen, and keeping the published state, the engine and
/// the defaults in step.
@MainActor
final class ProfileManager: ObservableObject {
    /// The three menu-bar Quick EQ tone positions. See `QuickTone`.
    struct ToneControls: Equatable {
        var bass: Double = 0
        var mid: Double = 0
        var treble: Double = 0

        var isNeutral: Bool { self == ToneControls() }
    }

    /// Every preset CoreEQ knows about. See `PresetLibrary` — a value type, so
    /// changing it republishes without any nested-observation plumbing.
    @Published private(set) var library: PresetLibrary

    @Published private(set) var activeProfileName: String

    /// The complete chain being rendered: eleven ladder filters followed by any
    /// free filters. The single source of truth for the engine and the graph.
    @Published private(set) var currentFilters: [EQFilter]

    /// Output trim in dB, applied after the chain. Part of the working state
    /// alongside `currentFilters`, and saved into the preset with it.
    @Published private(set) var currentPreamp: Double

    /// Tone positions dialed in from the menu-bar Quick EQ, layered on top of
    /// the active profile. Kept separate from `currentFilters` so the popover
    /// sliders can restore their positions.
    @Published private(set) var tone = ToneControls()

    /// Whether the trim is being computed from the chain. See `AutoGain`.
    @Published private(set) var isAutoGain = false

    /// Which of the two working states is being heard. See `ABSlot`.
    @Published private(set) var abSlot: ABSlot = .a

    /// Whether the chain on screen is a temporary preview rather than the
    /// active preset. See `beginAudition` — a preview is heard and drawn like
    /// any other chain, but it is never written to the user's presets or to the
    /// device's persisted slot.
    @Published private(set) var isAuditioning = false

    /// The state not currently being heard, kept so switching back is exact.
    /// Nil until the user has reached for the other slot once.
    private var alternate: WorkingState?

    /// Unsaved edits to the presets not being heard, by name. See
    /// `DeviceEQState.edits`.
    @Published private var edits: [String: WorkingState] = [:]

    /// The same for the A/B slot not being heard.
    private var alternateEdits: [String: WorkingState] = [:]

    /// The working state an audition is previewing over, kept so `endAudition`
    /// can put it back exactly. Nil whenever `isAuditioning` is false.
    private var auditionSnapshot: WorkingState?

    /// The profile being auditioned, used as the name an unnamed save takes.
    private var auditionedProfileName: String?

    /// The preset the sidebar should be showing as an editable text field, or
    /// nil when no rename is in progress.
    ///
    /// Lives here rather than in the sidebar's own `@State` because the request
    /// comes from here — `addProfile` and `duplicateProfile` end in one — and a
    /// freshly created preset should always land with its name selected. The
    /// sidebar is the only reader; everyone else just asks for a rename.
    @Published var profileAwaitingRename: String?

    private let settings: SettingsStore

    /// Undo and Redo for the sound. The main window hands this to the Edit menu.
    ///
    /// Covers changes to a preset's working state, Revert included. Saving and
    /// choosing a preset are not steps: one writes what is already there, the
    /// other is navigation.
    ///
    /// Steps are closed here, by `edit`, and not by the end of an event: that
    /// left one open, and changes made minutes apart were undone together.
    let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }()
    private var coalescer = EditCoalescer()
    /// True inside `edit`, so one change made of two is one step.
    private var isEditing = false
    /// Replaced by tests, which cannot wait for a pause.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// Persistent UID of the output device whose state is currently loaded, or
    /// nil before one is known. Everything the user changes is written to this
    /// device's slot.
    private(set) var outputDeviceUID: String?

    init(settings: SettingsStore, outputDeviceUID: String? = nil) {
        self.settings = settings
        // Falling back to the device this app was last filing under, because
        // "Core Audio has no answer yet" and "there is genuinely no device" look
        // identical here and only one of them is true at launch. Picking the
        // remembered device restores the session the user actually left; picking
        // nothing files everything they then do into a slot no real device ever
        // reads again, which is how a no-device slot ends up holding a real
        // preset and a real A/B pair.
        let device = outputDeviceUID ?? settings.lastOutputDeviceUID
        self.outputDeviceUID = device
        if device != nil { settings.lastOutputDeviceUID = device }

        // Presets saved before filters carried an id get a new one on every
        // launch until they are written again, so no working chain could ever
        // match them. Written back once, here, they keep the ids from now on.
        //
        // Written back exactly as they were read, ids added and nothing else:
        // the library drops a preset whose name a built-in has since taken, and
        // writing *its* list would delete that preset on upgrade, unasked. The
        // library is built from the same values, so the ids it holds are the
        // ones on disk.
        let stored = settings.userProfiles
        if stored.contains(where: { $0.filters.contains { !$0.isBand && $0.hasGeneratedID } }) {
            settings.userProfiles = stored
        }
        let library = PresetLibrary(stored: stored)
        self.library = library

        let state =
            Self.migratedStateIfNeeded(settings: settings, deviceUID: device)
            ?? settings.deviceStates[Self.slot(for: device)]
            ?? DeviceEQState(profileName: BuiltInProfiles.defaultProfileName)

        let resolved = state.resolved(against: library.all)
        self.activeProfileName = resolved.profileName
        self.currentFilters = resolved.filters
        self.currentPreamp = resolved.preamp
        self.tone = ToneControls(bass: resolved.bass, mid: resolved.mid, treble: resolved.treble)
        self.isAutoGain = resolved.autoGain
        self.abSlot = state.liveSlot
        self.alternate = state.alternate
        self.edits = state.edits
        self.alternateEdits = state.alternateEdits
    }

    // MARK: - Output device

    /// Points the manager at a different output device: the state on screen is
    /// filed under the device it was made for, and whatever that device last
    /// had is loaded in its place.
    ///
    /// A device never seen before starts at the default preset, as a device
    /// never seen before starts at a default volume — inheriting whatever
    /// happened to be playing would make the first switch stick in a way the
    /// user never asked for.
    func setOutputDevice(uid: String?) {
        // Nil is the absence of a device, not a different one. Pull a jack and
        // the system default is briefly nothing at all before the fallback
        // appears, and treating that gap as a device change swaps the whole
        // working state into the no-device slot: the preset on screen is
        // replaced by whatever was last filed there, and the chain being
        // listened to is filed away under no device — which is how a slot keyed
        // on nothing ends up holding a real preset and a real chain.
        //
        // Holding still is also what the user sees. Moving a cable is not an
        // edit, and the sound should not change because the hardware blinked.
        guard let uid else { return }
        guard uid != outputDeviceUID else { return }
        // An audition belongs to the device it was started on. Its snapshot
        // must not follow the state to another device, where restoring it would
        // overwrite that device's slot with one it never saw.
        endAudition()
        persistDeviceState()
        clearUndo()
        outputDeviceUID = uid
        settings.lastOutputDeviceUID = uid

        let state =
            settings.deviceStates[Self.slot(for: uid)]
            ?? DeviceEQState(profileName: BuiltInProfiles.defaultProfileName)
        apply(state)
    }

    private func apply(_ state: DeviceEQState) {
        apply(state.resolved(against: profiles))
        abSlot = state.liveSlot
        alternate = state.alternate
        edits = state.edits
        alternateEdits = state.alternateEdits
    }

    private func apply(_ resolved: WorkingState.Resolved) {
        activeProfileName = resolved.profileName
        currentFilters = resolved.filters
        currentPreamp = resolved.preamp
        tone = ToneControls(bass: resolved.bass, mid: resolved.mid, treble: resolved.treble)
        isAutoGain = resolved.autoGain
    }

    /// Key for a device's slot. The empty string stands for "no output device",
    /// which no real UID can collide with.
    private static func slot(for uid: String?) -> String { uid ?? "" }

    /// Moves state written before the per-device model into the current
    /// device's slot, so an update doesn't read as having lost the user's EQ.
    /// Runs once: the legacy keys are cleared as they are consumed.
    private static func migratedStateIfNeeded(
        settings: SettingsStore,
        deviceUID: String?
    ) -> DeviceEQState? {
        guard settings.deviceStates.isEmpty, let name = settings.activeProfileName else {
            return nil
        }

        var state = DeviceEQState(profileName: name)
        state.filters = settings.workingFilters
        state.preamp = settings.workingPreamp ?? 0
        state.tone = settings.tone

        if state.filters == nil, let legacy = settings.legacyCustomGains,
            legacy.count == BuiltInProfiles.bandCount
        {
            var chain = BuiltInProfiles.emptyBandChain()
            for slot in 0..<BuiltInProfiles.bandCount {
                chain[slot].gain = legacy[slot].clamped(to: BuiltInProfiles.gainRange)
            }
            state.filters = chain
        }

        settings.deviceStates = [slot(for: deviceUID): state]
        settings.activeProfileName = nil
        settings.workingFilters = nil
        settings.workingPreamp = nil
        settings.tone = nil
        settings.legacyCustomGains = nil
        return state
    }

    /// Built-in profiles first, then the user's own — the order the sidebar and
    /// the menu bar present them in.
    var profiles: [EQProfile] { library.all }

    /// The preset the working chain was loaded from. Everything "unsaved" is
    /// measured against this.
    var activeProfile: EQProfile {
        library.profile(named: activeProfileName) ?? library.builtIn[0]
    }

    /// The two groups the sidebar lists, filtered by what was typed into its
    /// search field.
    ///
    /// Each typed word on its own, anywhere in the name, so "boost" finds Bass
    /// Booster and Treble Booster; see `SearchQuery` for the whole rule.
    ///
    /// Lives here rather than in the sidebar because it is a question about the
    /// preset library, and because a view is a place tests cannot reach.
    func profiles(matching term: String) -> (user: [EQProfile], builtIn: [EQProfile]) {
        library.matching(term)
    }

    func profile(named name: String) -> EQProfile? {
        library.profile(named: name)
    }

    // MARK: - Reading the chain

    /// The eleven ladder filters, in slot order. What the slider strip draws.
    var bandFilters: [EQFilter] {
        Array(currentFilters.prefix(BuiltInProfiles.bandCount))
    }

    /// Everything the user added by hand. What the filter list draws.
    var freeFilters: [EQFilter] {
        Array(currentFilters.dropFirst(BuiltInProfiles.bandCount))
    }

    var canAddFilter: Bool {
        freeFilters.count < BuiltInProfiles.maxFreeFilters
    }

    // MARK: - Presets

    /// Selecting a profile replaces the entire chain — free filters, trim and
    /// Quick EQ tone included. A preset is the complete sound, so nothing is
    /// left over from the one before.
    ///
    /// Unsaved edits belong to the preset they were made on: they are kept when
    /// it is left and come back when it is chosen again, until they are saved or
    /// reverted. Choosing the preset already playing changes nothing.
    func setActiveProfile(name: String) {
        guard let profile = profile(named: name) else { return }
        // Committing to a preset ends any preview of another: the snapshot is
        // restored first, then replaced, so a preview can never become the
        // active selection by accident.
        endAudition()
        guard profile.name != activeProfileName else { return }
        keepEdits(currentDeviceState().live)
        load(profile.name)
    }

    /// Files `state` as its preset's unsaved edits, or clears them when there
    /// are none.
    private func keepEdits(_ state: WorkingState) {
        guard let saved = profile(named: state.profileName) else { return }
        edits[saved.name] = Self.differs(state, from: saved) ? state : nil
    }

    /// Makes `name` the active preset, with whatever edits were kept for it.
    /// What was playing is replaced; keeping it is the caller's decision.
    private func load(_ name: String) {
        guard let profile = profile(named: name) else { return }
        let state =
            edits.removeValue(forKey: name)
            ?? WorkingState(
                profileName: name, preamp: profile.preamp, autoGain: profile.autoGain)
        apply(state.resolved(against: profiles))
        persistDeviceState()
        coalescer.reset()
    }

    /// Creates a user preset from `filters` (the working chain by default) and
    /// makes it active. Returns the name it was actually stored under, which is
    /// `name` made unique against the existing profiles.
    @discardableResult
    func addProfile(
        named name: String = ProfileManager.newPresetName,
        filters: [EQFilter]? = nil,
        preamp: Double? = nil,
        autoGain: Bool? = nil
    ) -> String {
        let profile = EQProfile(
            name: name,
            filters: filters ?? currentFilters,
            preamp: preamp ?? currentPreamp,
            autoGain: autoGain ?? isAutoGain
        )
        // Made from the working chain, the new preset *is* the edited sound: the
        // edits have moved into it, and the preset they were made on goes back
        // to as saved. Made from anything else, they stay where they are.
        let takesEdits = filters == nil && !isAuditioning
        endAudition()
        if !takesEdits { keepEdits(currentDeviceState().live) }
        return addAndSelect(profile)
    }

    /// Stores `profile` and makes it active, ready to be named. Like `load`, it
    /// replaces what was playing without keeping it.
    private func addAndSelect(_ profile: EQProfile) -> String {
        clearUndo()
        let stored = library.add(profile)
        persistUserProfiles()
        load(stored)
        profileAwaitingRename = stored
        return stored
    }

    /// Asks the sidebar to put `name` into inline editing. Built-in profiles
    /// can't be renamed, so requesting one is a no-op.
    func beginRename(of name: String) {
        guard canEditProfile(named: name) else { return }
        profileAwaitingRename = name
    }

    /// Copies any profile — built-in or user — into a new user preset named
    /// "<name> copy", and makes it active.
    ///
    /// The copy is of the preset as it sounds, unsaved edits included, so
    /// duplicating the one playing changes nothing you hear. The original keeps
    /// its edits: unlike a new preset, a duplicate takes nothing from it.
    @discardableResult
    func duplicateProfile(named name: String) -> String? {
        guard let source = workingProfile(named: name) else { return nil }
        return addProfile(
            named: String(
                localized: "\(source.displayName) copy",
                comment: "Name of a duplicated preset, such as “Jazz copy”"),
            filters: source.filters, preamp: source.preamp, autoGain: source.autoGain)
    }

    /// Renames a user preset. Built-in profiles and empty names are ignored, and
    /// a name that collides with an existing profile gets a numeric suffix.
    @discardableResult
    func renameProfile(named name: String, to newName: String) -> String? {
        guard let unique = library.rename(name, to: newName) else { return nil }
        clearUndo()
        persistUserProfiles()
        if activeProfileName == name {
            activeProfileName = unique
            persistDeviceState()
        }
        renameInDeviceStates(from: name, to: unique)
        return unique
    }

    /// Deletes a user preset. If it was active, the selection falls back to the
    /// neighbouring preset, or to Flat when no user presets remain.
    func deleteProfile(named name: String) {
        guard let fallback = library.remove(name) else { return }
        clearUndo()
        persistUserProfiles()
        if profileAwaitingRename == name { profileAwaitingRename = nil }

        // Only the preset being listened to needs replacing; deleting any other
        // leaves the sound alone. Its edits go with it, so this loads the
        // fallback directly rather than through `setActiveProfile`.
        if activeProfileName == name {
            endAudition()
            load(fallback)
        }
        removeFromDeviceStates(name)
    }

    /// Writes the working chain into the active user preset, so the current
    /// sound — bands and free filters together — becomes the preset's saved
    /// state.
    func saveChangesToActiveProfile() {
        // Saving ends a preview first, and by restoring rather than dropping
        // it: the audition is discarded, and what the user's own edits to the
        // active preset were is what actually gets written.
        endAudition()
        guard library.isEditable(activeProfileName) else { return }
        library.update(
            activeProfileName,
            filters: currentFilters,
            preamp: currentPreamp,
            autoGain: isAutoGain
        )
        persistUserProfiles()
        tone = ToneControls()
        chainDidChange()
        // An edit made after saving is its own step, so Undo can stop at what
        // was saved.
        coalescer.reset()
    }

    func canEditProfile(named name: String) -> Bool {
        library.isEditable(name)
    }

    // MARK: - Audition

    /// Previews `profile` on the running engine and on screen without making it
    /// the active preset or writing anything down.
    ///
    /// An audition is for hearing a curve before deciding whether to keep it —
    /// the AutoEQ catalog's live preview. The chain and trim mode are applied
    /// exactly as selecting the preset would apply them, and the Quick EQ tone
    /// is re-centred for the same reason selecting a preset re-centres it: a
    /// preset is a complete sound. None of that is committed:
    /// `activeProfileName` does not move, no user preset is created, and
    /// `persistDeviceState` is suppressed while `isAuditioning` is true.
    ///
    /// The first call snapshots the working state; calling again while already
    /// auditioning simply swaps in the new profile, so the snapshot still
    /// describes the state before the *first* preview and `endAudition` returns
    /// there rather than to the previous preview.
    func beginAudition(_ profile: EQProfile) {
        if !isAuditioning {
            auditionSnapshot = WorkingState(
                profileName: activeProfileName,
                filters: currentFilters,
                preamp: currentPreamp,
                tone: tone.isNeutral ? nil : [tone.bass, tone.mid, tone.treble],
                autoGain: isAutoGain
            )
        }
        auditionedProfileName = profile.name

        // The trim is settled before anything is published, so the engine is
        // told one preamp per preview. Assigning the stored trim and then the
        // computed one sent two, and the first was the wrong one to hear.
        let filters = FilterChain.normalized(profile.filters)
        let preamp = profile.autoGain ? AutoGain.trim(for: filters) : profile.preamp
        // A preset carries whether its trim is computed, exactly as selecting
        // one does.
        isAutoGain = profile.autoGain
        tone = ToneControls()
        isAuditioning = true
        currentPreamp = preamp
        currentFilters = filters
        chainDidChange()
    }

    /// Puts the pre-audition working state back on screen and in the slot, and
    /// clears the preview. A no-op when nothing is being auditioned.
    func endAudition() {
        guard isAuditioning, let snapshot = auditionSnapshot else { return }
        restore(snapshot)
        // Cleared before `chainDidChange`, so the restored state is filed as
        // usual rather than being suppressed as a preview.
        clearAudition()
        chainDidChange()
    }

    /// Keeps the auditioned chain as a user preset and makes it active.
    ///
    /// The audition is dropped without restoring: the chain it was previewing
    /// is the thing being kept. Returns the name the preset was stored under, or
    /// nil when nothing is being auditioned.
    @discardableResult
    func saveAuditionAsPreset(named name: String? = nil) -> String? {
        guard isAuditioning else { return nil }
        let filters = currentFilters
        let preamp = currentPreamp
        // Read before `clearAudition`, which drops the auditioned name.
        let storedName = name ?? auditionedProfileName ?? Self.newPresetName

        // Not `endAudition`: restoring first would play the old chain for a
        // moment between the preview and the preset made from it. The edits the
        // preview was covering are kept straight from the snapshot instead.
        if let auditionSnapshot { keepEdits(auditionSnapshot) }
        clearAudition()
        return addAndSelect(
            EQProfile(name: storedName, filters: filters, preamp: preamp, autoGain: isAutoGain))
    }

    // MARK: - Import and Export

    struct ImportPreview: Equatable {
        let name: String
        let filterCount: Int
        let preamp: Double
        /// Free filters trimmed to fit `BuiltInProfiles.maxFreeFilters`.
        let droppedFilterCount: Int
        /// Lines the parser could not model (`GraphicEQ:`, `Convolution:`, …).
        /// Informational only — the import still succeeds.
        let unparsedLines: [String]
        /// Values clamped into CoreEQ's ranges. Informational, like the above.
        let adjustedValueCount: Int
        /// Whether `name` is only the placeholder — text from the clipboard or a
        /// drop has none of its own — so committing should ask for a real one.
        let needsName: Bool
        /// The chains this import could become and what each choice changes.
        let candidates: ImportCandidates

        /// What an import would change, and how far it moves the response.
        var disclosure: ImportDisclosure { candidates.disclosure }
        /// Whether the user may choose to clip beyond-band values.
        var offersClipChoice: Bool { candidates.offersClipChoice }
        /// Whether the import needs confirmation before it commits.
        var requiresConfirmation: Bool { candidates.disclosure.requiresConfirmation }
        /// How many values could be clipped into the graphic range.
        var clippableCount: Int { candidates.disclosure.clippableCount }
    }

    enum ExportError: LocalizedError, Equatable {
        case presetNotFound(String)

        var errorDescription: String? {
            switch self {
            case .presetNotFound(let name):
                return String(
                    localized: "The preset “\(name)” no longer exists.", comment: "Export error")
            }
        }
    }

    /// What an import is called until the user names it.
    nonisolated static var untitledImportName: String {
        String(localized: "Imported Preset", comment: "Name of an imported preset with no name")
    }

    /// What a new preset is called until the user names it.
    nonisolated static var newPresetName: String {
        String(localized: "New Preset", comment: "Name of a newly created preset")
    }

    /// Parses preset text — EqualizerAPO / AutoEQ or `.coreeq` — without
    /// touching the library. Nothing is added until `commitImport`.
    ///
    /// `suggestedName` is the file's name when there is a file. Without one the
    /// preset is named by its own content when it has a name (`.coreeq`), or
    /// by the placeholder, which `commitImport` then puts up for rename.
    func previewImport(
        text: String, suggestedName: String? = nil, sampleRate: Double = 44_100
    ) throws -> ImportPreview {
        let parsed = try ParametricEQParser.parse(
            text: text, defaultName: suggestedName ?? Self.untitledImportName,
            sampleRate: sampleRate)
        return ImportPreview(
            name: parsed.name,
            // `parsed.filters` always begins with the eleven ladder bands, so the
            // raw count would read "12 filters" for a single-filter import. Count
            // what the user actually brought in.
            filterCount: parsed.filters.filter { !$0.isBand }.count,
            preamp: parsed.preamp,
            droppedFilterCount: parsed.droppedFilterCount,
            unparsedLines: parsed.unparsedLines,
            adjustedValueCount: parsed.adjustedValueCount,
            needsName: suggestedName == nil && parsed.name == Self.untitledImportName,
            candidates: parsed.candidates)
    }

    /// Wraps an already-parsed pair of chains — the AutoEQ catalog's path, where
    /// the profile is built rather than read from text — in a preview.
    func previewImport(
        candidates: ImportCandidates, name: String, needsName: Bool = false
    ) -> ImportPreview {
        let exact = candidates.exact
        return ImportPreview(
            name: name,
            filterCount: exact.filters.filter { !$0.isBand }.count,
            preamp: exact.preamp,
            droppedFilterCount: candidates.disclosure.adjustments.filter {
                $0.kind == .droppedFilter
            }.count,
            unparsedLines: [],
            adjustedValueCount: candidates.disclosure.adjustments.filter {
                $0.kind != .keptBeyondBandRange && $0.kind != .droppedFilter
            }.count,
            needsName: needsName,
            candidates: candidates)
    }

    /// Reads a preset file and parses it, named after the file.
    ///
    /// The size is checked before anything is read: this runs on the main
    /// actor, and a file someone chose by mistake can be any size at all.
    func previewImport(fileAt url: URL, sampleRate: Double = 44_100) throws -> ImportPreview {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= ParametricEQParser.maxFileSize else {
            throw ParametricEQParser.ParseError.fileTooLarge
        }
        let text = try ParametricEQParser.decodeText(Data(contentsOf: url))
        return try previewImport(
            text: text,
            suggestedName: Self.cleanPresetName(
                from: url.deletingPathExtension().lastPathComponent),
            sampleRate: sampleRate)
    }

    /// Adds a previewed preset to the library and makes it active. A preset
    /// with only the placeholder name lands in inline rename, the way a new
    /// preset does.
    ///
    /// Keep-exact is the default, so an import the user did not ask to clip
    /// preserves every representable value. `choice` only bites when the
    /// preview actually offers a clip: a chain with no beyond-band bells has
    /// the same filters either way.
    @discardableResult
    func commitImport(_ preview: ImportPreview, choice: ImportChoice = .keepExact) -> String {
        let source =
            (choice == .clipBeyondBandRange && preview.offersClipChoice)
            ? preview.candidates.clipped : preview.candidates.exact
        // `add` makes the name unique.
        let stored = library.add(
            EQProfile(
                name: preview.name, filters: source.filters,
                preamp: source.preamp, autoGain: source.autoGain))
        persistUserProfiles()
        setActiveProfile(name: stored)
        if preview.needsName { profileAwaitingRename = stored }
        return stored
    }

    /// Cleans common AutoEQ and EqualizerAPO suffixes from imported file names.
    static func cleanPresetName(from filename: String) -> String {
        var name = filename
        let suffixes = [
            " ParametricEq", " ParametricEQ", " parametric-eq", " parametriceq",
            " EqualizerAPO", " EqualizerApo", " equalizer-apo", " equalizerapo",
            " GraphicEq", " GraphicEQ", " graphic-eq", " graphiceq",
            " Preset", " preset",
        ]
        for suffix in suffixes {
            if name.hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
            }
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? untitledImportName : trimmed
    }

    /// Exports a profile to standard EqualizerAPO text representation.
    func exportProfileToEqualizerAPO(named name: String) throws -> String {
        guard let profile = workingProfile(named: name) else {
            throw ExportError.presetNotFound(name)
        }
        return ParametricEQSerializer.serializeToEqualizerAPO(profile)
    }

    /// Exports a profile to native `.coreeq` JSON representation.
    func exportProfileToJSON(named name: String) throws -> String {
        guard let profile = workingProfile(named: name) else {
            throw ExportError.presetNotFound(name)
        }
        return try ParametricEQSerializer.serializeToCoreEQJSON(profile)
    }

    /// `name` as choosing it would sound: the saved preset with any unsaved
    /// edits and Quick EQ tone applied. What exporting it writes, what duplicating
    /// it copies, and what its badge in the menu draws.
    ///
    /// The convention every Mac app's Export follows: an edited document exports
    /// with its edits, and the saved version is one Revert away. Offering both
    /// would ask a question almost nobody needs answered.
    func workingProfile(named name: String) -> EQProfile? {
        guard var profile = profile(named: name) else { return nil }
        if profile.name == activeProfileName {
            profile.filters = currentFilters
            profile.preamp = currentPreamp
            profile.autoGain = isAutoGain
        } else if let kept = edits[profile.name]?.resolved(against: profiles) {
            profile.filters = kept.filters
            profile.preamp = kept.preamp
            profile.autoGain = kept.autoGain
        }
        return profile
    }

    // MARK: - Band editing

    func setGain(_ gain: Double, forBandAt slot: Int) {
        guard slot < BuiltInProfiles.bandCount, currentFilters.indices.contains(slot) else {
            return
        }
        edit(.band(slot)) {
            currentFilters[slot].gain = gain.clamped(to: BuiltInProfiles.gainRange)
            chainDidChange()
        }
    }

    /// Restores a single band to the active profile's original value
    /// (Lightroom-style double-click reset).
    func resetBand(at slot: Int) {
        let profileBands = activeProfile.bandFilters
        guard slot < BuiltInProfiles.bandCount,
            currentFilters.indices.contains(slot),
            profileBands.indices.contains(slot)
        else { return }
        edit {
            currentFilters[slot].gain = profileBands[slot].gain
            chainDidChange()
        }
    }

    // MARK: - Free filters

    /// Adds a filter and returns its id. Refuses past `maxFreeFilters`, which
    /// keeps both the window and the render budget bounded.
    @discardableResult
    func addFilter(
        kind: EQFilter.Kind = .bell,
        frequency: Double = 1_000,
        gain: Double = 0,
        q: Double = 1.0
    ) -> UUID? {
        guard canAddFilter else { return nil }
        let filter = EQFilter(
            kind: kind,
            frequency: frequency.clamped(to: BuiltInProfiles.filterFrequencyRange),
            gain: gain.clamped(to: BuiltInProfiles.filterGainRange),
            q: q.clamped(to: BuiltInProfiles.qRange(for: kind)),
            colorIndex: nextColorIndex
        )
        edit {
            currentFilters.append(filter)
            chainDidChange()
        }
        return filter.id
    }

    func removeFilter(id: UUID) {
        guard let index = indexOfFreeFilter(id: id) else { return }
        edit {
            currentFilters.remove(at: index)
            chainDidChange()
        }
    }

    /// A bell's Q can be narrower than any other kind's, so changing kind
    /// brings it back within the new kind's range.
    func setFilterKind(_ kind: EQFilter.Kind, id: UUID) {
        updateFreeFilter(id: id) {
            $0.kind = kind
            $0.q = $0.q.clamped(to: BuiltInProfiles.qRange(for: kind))
        }
    }

    func setFilterFrequency(_ frequency: Double, id: UUID) {
        updateFreeFilter(id: id, continuous: true) {
            $0.frequency = frequency.clamped(to: BuiltInProfiles.filterFrequencyRange)
        }
    }

    func setFilterGain(_ gain: Double, id: UUID) {
        updateFreeFilter(id: id, continuous: true) {
            $0.gain = gain.clamped(to: BuiltInProfiles.filterGainRange)
        }
    }

    func setFilterQ(_ q: Double, id: UUID) {
        updateFreeFilter(id: id, continuous: true) {
            $0.q = q.clamped(to: BuiltInProfiles.qRange(for: $0.kind))
        }
    }

    func setFilterEnabled(_ isEnabled: Bool, id: UUID) {
        updateFreeFilter(id: id) { $0.isEnabled = isEnabled }
    }

    /// Tags a filter with a palette colour. See `BandColor`.
    func setFilterColor(_ colorIndex: Int, id: UUID) {
        updateFreeFilter(id: id) { $0.colorIndex = colorIndex }
    }

    /// The first palette colour no free filter is wearing, so bands added one
    /// after another are told apart at a glance. Once the palette is used up it
    /// cycles, which is the point at which the number beside the swatch is
    /// doing the work anyway.
    private var nextColorIndex: Int {
        let used = Set(freeFilters.map(\.colorIndex))
        return (0..<EQFilter.colorCount).first { !used.contains($0) }
            ?? (freeFilters.count % EQFilter.colorCount)
    }

    /// Double-click on a filter's node: back to where the active preset has
    /// it, as a double-click on a band restores the band's gain. Frequency and
    /// gain both, because those are what dragging the node changes; kind and Q
    /// are edited in the list and stay as they are.
    ///
    /// A filter the preset does not have — added, or lifted out of the slider
    /// strip, since it was selected — has nowhere to go back to, and goes to
    /// 0 dB where it stands.
    ///
    /// Delete lives in the context menu, because an accidental reset is
    /// recoverable in a way an accidental delete is not.
    func resetFilter(id: UUID) {
        let saved = activeProfile.filters.first { !$0.isBand && $0.id == id }
        updateFreeFilter(id: id) {
            if let saved {
                $0.frequency = saved.frequency
                $0.gain = saved.gain
            } else {
                $0.gain = 0
            }
        }
    }

    /// Lifts a band out of the slider strip and into the filter list, where its
    /// frequency and Q become editable.
    ///
    /// The filter keeps its kind, frequency, gain, and Q, so its coefficients —
    /// and the sound — are unchanged. Its slot stays in the strip at 0 dB, which
    /// is identity, so the ladder keeps its eleven sliders and the chain sums to
    /// exactly what it did before. This is a move, not a conversion; the reverse
    /// is not offered, because fitting free filters back onto a fixed ladder
    /// would be an approximation.
    @discardableResult
    func editBandAsFilter(slot: Int) -> UUID? {
        guard canAddFilter,
            slot < BuiltInProfiles.bandCount,
            currentFilters.indices.contains(slot)
        else { return nil }
        var lifted = currentFilters[slot].unbound()
        // A band carries the ladder's default colour; as a free filter it needs
        // one of its own, or every lifted band would arrive green.
        lifted.colorIndex = nextColorIndex
        edit {
            currentFilters[slot].gain = 0
            currentFilters[slot].isEnabled = true
            currentFilters.append(lifted)
            chainDidChange()
        }
        return lifted.id
    }

    // MARK: - A/B

    /// Puts the other working state in front.
    ///
    /// Both slots hold a complete sound — preset, chain, trim, tone — so this is
    /// a comparison rather than an undo: everything about what you were hearing
    /// is kept, and comes back untouched when you switch again.
    ///
    /// A slot reached for the first time starts as a copy of the one it replaces,
    /// which is what makes the first switch silent. Starting it at Flat would
    /// mean the first thing A/B ever did was change the sound, and the point of
    /// the control is to change nothing until you ask it to.
    func setSlot(_ slot: ABSlot) {
        guard slot != abSlot else { return }
        // A/B compares real working states, so a preview is restored away
        // before the swap: its snapshot must not be wired into a slot.
        endAudition()

        var state = currentDeviceState()
        state.swapSlots()
        apply(state)
        persistDeviceState()
        coalescer.reset()
    }

    // MARK: - Quick EQ tone

    /// Updates one or more Quick EQ tone positions and re-derives the band gains
    /// as `activeProfile + tone offsets`, replacing any per-band tweaks. Free
    /// filters are left alone: the tone controls are a shortcut into the ladder,
    /// not into the whole chain.
    func setTone(bass: Double? = nil, mid: Double? = nil, treble: Double? = nil) {
        edit(.tone(bass: bass != nil, mid: mid != nil, treble: treble != nil)) {
            if let bass { tone.bass = bass.clamped(to: QuickTone.range) }
            if let mid { tone.mid = mid.clamped(to: QuickTone.range) }
            if let treble { tone.treble = treble.clamped(to: QuickTone.range) }

            let profileBands = activeProfile.bandFilters
            let offsets = QuickTone.offsets(bass: tone.bass, mid: tone.mid, treble: tone.treble)
            for slot in 0..<min(BuiltInProfiles.bandCount, currentFilters.count) {
                let base = profileBands[safe: slot]?.gain ?? 0
                currentFilters[slot].gain = (base + offsets[slot]).clamped(
                    to: BuiltInProfiles.gainRange)
            }
            chainDidChange()
        }
    }

    /// Restores the active profile's chain and re-centres the Quick EQ tone
    /// controls.
    func resetToActiveProfile() {
        // Reverting is a decision about the real working state, so a preview is
        // restored away before the reset is applied on top of it.
        endAudition()
        edit {
            tone = ToneControls()
            let profile = activeProfile
            currentFilters = profile.filters
            currentPreamp = profile.preamp
            isAutoGain = profile.autoGain
            chainDidChange()
        }
    }

    // MARK: - Undo

    /// Where an undo step goes back to: a preset's working state, in the A/B
    /// slot it was made in.
    private struct UndoPoint: Equatable {
        var slot: ABSlot
        var state: WorkingState
    }

    private var undoPoint: UndoPoint {
        var state = currentDeviceState().live
        // Always the chain itself. Nil means "as saved", and saving in between
        // would change what that is.
        state.filters = currentFilters
        return UndoPoint(slot: abSlot, state: state)
    }

    /// Runs `change`, and makes it a step Undo can take back when it changed
    /// anything. Every function that edits the sound goes through here.
    private func edit(_ control: EditCoalescer.Control? = nil, _ change: () -> Void) {
        // A preview is not an edit, and has its own way back.
        guard !isEditing, !isAuditioning else { return change() }
        isEditing = true
        let before = undoPoint
        change()
        isEditing = false

        guard undoPoint != before, coalescer.startsNewStep(control, at: now()) else { return }
        undoManager.beginUndoGrouping()
        registerUndo(to: before)
        undoManager.endUndoGrouping()
    }

    private func registerUndo(to point: UndoPoint) {
        undoManager.registerUndo(withTarget: self) { manager in
            MainActor.assumeIsolated { manager.go(to: point) }
        }
    }

    /// Undoes or redoes one step. A step made on another preset, or in the other
    /// slot, goes there first: the change has to be seen and heard to be undone.
    private func go(to point: UndoPoint) {
        endAudition()
        setSlot(point.slot)
        setActiveProfile(name: point.state.profileName)
        // Registered while undoing, this becomes the redo, and the reverse.
        registerUndo(to: undoPoint)
        coalescer.reset()
        apply(point.state.resolved(against: profiles))
        persistDeviceState()
    }

    /// Forgets every step, when what they go back to is no longer there: another
    /// output device has its own sound, and steps refer to a preset by name.
    private func clearUndo() {
        undoManager.removeAllActions(withTarget: self)
        coalescer.reset()
    }

    // MARK: - Output trim

    /// Sets the trim by hand. Ignored while the trim is being computed: a
    /// caller that means to override Auto says so with `takeOverPreamp`.
    func setPreamp(_ dB: Double) {
        guard !isAutoGain else { return }
        edit(.preamp) {
            currentPreamp = dB.clamped(to: BuiltInProfiles.preampRange)
            persistDeviceState()
        }
    }

    /// The slider's way in: a hand on the trim takes it over from Auto.
    ///
    /// The slider used to be disabled while Auto was on, and looked no
    /// different, so someone new to it found a control that would not move and
    /// no reason why. Now dragging it turns Auto off and sets the value, as
    /// touching a fader overrides its automation; the Auto switch shows the
    /// change, and one click on it gives the trim back to the computation.
    func takeOverPreamp(_ dB: Double) {
        edit(.preamp) {
            isAutoGain = false
            setPreamp(dB)
        }
    }

    /// Puts the trim back to what the active preset asks for, as a band's
    /// double-click puts its gain back: the computed trim when the preset uses
    /// Auto, its stored number when it doesn't.
    ///
    /// For a computed preset that means switching Auto back on, which is also
    /// the quick way back after a drag took the trim over.
    func resetPreamp() {
        let profile = activeProfile
        if profile.autoGain {
            setAutoGain(true)
        } else {
            takeOverPreamp(profile.preamp)
        }
    }

    /// Turns the computed trim on or off.
    ///
    /// Switching it on takes the trim over immediately, so the effect is audible
    /// at the moment the user asks for it rather than at the next edit.
    /// Switching it off leaves the number where the computation had it — the
    /// slider becomes yours again at the value you were already hearing, which
    /// is the only value that makes the transition silent.
    func setAutoGain(_ isOn: Bool) {
        guard isOn != isAutoGain else { return }
        edit {
            isAutoGain = isOn
            if isOn { currentPreamp = AutoGain.trim(for: currentFilters) }
            persistDeviceState()
        }
    }

    /// Called by everything that changes the chain: recomputes the trim when it
    /// is being computed, then files the result.
    ///
    /// One funnel rather than a recomputation at each of the sixteen call sites,
    /// so a new way to edit the chain cannot forget to keep the trim in step.
    private func chainDidChange() {
        if isAutoGain {
            // Published only when it moves: every assignment reaches the
            // engine, even one that changes nothing.
            let trim = AutoGain.trim(for: currentFilters)
            if trim != currentPreamp { currentPreamp = trim }
        }
        persistDeviceState()
    }

    /// Whether the working state differs from the preset it came from — what
    /// puts "Edited" in the header and what decides whether a device's slot has
    /// a chain worth storing.
    ///
    /// Read on the drag path, so the preset is looked up once rather than once
    /// per term.
    var isModified: Bool {
        // A preview is measured against the preset it came from, not reported
        // as an unsaved edit of the preset still selected underneath it.
        if isAuditioning { return false }
        return Self.differs(
            filters: currentFilters, preamp: currentPreamp, autoGain: isAutoGain,
            from: activeProfile)
    }

    /// Whether `name` has unsaved edits, playing or not — what puts the dot on
    /// its row.
    func hasUnsavedEdits(_ name: String) -> Bool {
        if name == activeProfileName { return isModified }
        // Compared rather than taken from the entry's existence: the preset may
        // have been saved since, from the other slot or another device, as
        // exactly this.
        guard let kept = edits[name], let saved = profile(named: name) else { return false }
        return Self.differs(kept, from: saved)
    }

    private static func differs(_ state: WorkingState, from profile: EQProfile) -> Bool {
        differs(
            filters: state.filters ?? profile.filters, preamp: state.preamp,
            autoGain: state.autoGain, from: profile)
    }

    private static func differs(
        filters: [EQFilter], preamp: Double, autoGain: Bool, from profile: EQProfile
    ) -> Bool {
        if filters != profile.filters { return true }
        if autoGain != profile.autoGain { return true }
        // With Auto on the trim is derived from the chain, so it says nothing
        // the chain has not already been compared for. Comparing it against the
        // preset's stored number would mark every computed preset as edited the
        // moment it was selected — the number on screen is what the preset asks
        // for, not a departure from it.
        return autoGain ? false : preamp != profile.preamp
    }

    // MARK: - Private

    private func indexOfFreeFilter(id: UUID) -> Int? {
        guard let index = currentFilters.firstIndex(where: { $0.id == id }),
            index >= BuiltInProfiles.bandCount
        else { return nil }
        return index
    }

    /// `continuous` for what a drag, a knob, or a scroll sets: see
    /// `EditCoalescer`.
    private func updateFreeFilter(
        id: UUID, continuous: Bool = false, _ change: (inout EQFilter) -> Void
    ) {
        guard let index = indexOfFreeFilter(id: id) else { return }
        edit(continuous ? .filter(id) : nil) {
            change(&currentFilters[index])
            chainDidChange()
        }
    }

    /// Puts an audition snapshot's working state back, field for field. The
    /// snapshot always carries its chain, so `filters` only falls back to the
    /// active preset if one were ever stored empty.
    private func restore(_ snapshot: WorkingState) {
        activeProfileName = snapshot.profileName
        currentFilters = snapshot.filters ?? activeProfile.filters
        currentPreamp = snapshot.preamp
        isAutoGain = snapshot.autoGain
        let toneValues = snapshot.tone ?? [0, 0, 0]
        tone = ToneControls(bass: toneValues[0], mid: toneValues[1], treble: toneValues[2])
    }

    /// Drops the audition's snapshot and flag without touching the working
    /// state. Used by `saveAuditionAsPreset`, which keeps the previewed chain
    /// rather than restoring it.
    private func clearAudition() {
        auditionSnapshot = nil
        auditionedProfileName = nil
        isAuditioning = false
    }

    /// Files everything on screen under the current output device.
    ///
    /// One writer for the whole working state, so a new control can't be added
    /// that changes the sound without being remembered alongside the rest.
    private func persistDeviceState() {
        // A preview is not state: while an audition is running, nothing on
        // screen belongs in the device's slot. `endAudition` and
        // `saveAuditionAsPreset` clear the flag before filing the real result.
        guard !isAuditioning else { return }
        var states = settings.deviceStates
        states[Self.slot(for: outputDeviceUID)] = currentDeviceState()
        settings.deviceStates = states
    }

    /// Everything on screen, as the device's slot would store it.
    private func currentDeviceState() -> DeviceEQState {
        DeviceEQState(
            profileName: activeProfileName,
            // With a tone set the chain is stored even when it matches the
            // preset, or reading it back would apply the tone a second time.
            filters: isModified || !tone.isNeutral ? currentFilters : nil,
            preamp: currentPreamp,
            tone: tone.isNeutral ? nil : [tone.bass, tone.mid, tone.treble],
            autoGain: isAutoGain,
            alternate: alternate,
            liveSlot: abSlot,
            edits: edits,
            alternateEdits: alternateEdits
        )
    }

    /// Follows a preset rename into every device that had it selected, so the
    /// other devices don't silently fall back to Flat next time they're used.
    private func renameInDeviceStates(from name: String, to newName: String) {
        settings.deviceStates = settings.deviceStates.mapValues {
            var state = $0
            state.renamePreset(from: name, to: newName)
            return state
        }

        if alternate?.profileName == name {
            alternate?.profileName = newName
        }
        edits.renamePreset(from: name, to: newName)
        alternateEdits.renamePreset(from: name, to: newName)
    }

    /// Drops a deleted preset from every device, and from the slots held here.
    private func removeFromDeviceStates(_ name: String) {
        settings.deviceStates = settings.deviceStates.mapValues {
            var state = $0
            state.removePreset(name)
            return state
        }

        var current = currentDeviceState()
        current.removePreset(name)
        alternate = current.alternate
        edits = current.edits
        alternateEdits = current.alternateEdits
    }

    private func persistUserProfiles() {
        settings.userProfiles = library.user
    }

    /// `name` if no profile uses it, otherwise "name 2", "name 3", …
    private func uniqueName(from name: String) -> String {
        let taken = Set(profiles.map(\.name))
        guard taken.contains(name) else { return name }
        var suffix = 2
        while taken.contains("\(name) \(suffix)") {
            suffix += 1
        }
        return "\(name) \(suffix)"
    }
}
