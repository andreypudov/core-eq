import Foundation
import Testing

/// Unsaved edits belong to the preset they were made on, and stay there until
/// they are saved or reverted.
@MainActor final class PresetEditsTests {
    private let store: TemporaryDefaults
    private let defaults: UserDefaults
    private let settings: SettingsStore

    init() throws {
        store = try #require(TemporaryDefaults())
        defaults = store.values
        settings = SettingsStore(defaults: defaults)
    }

    isolated deinit {
        store.remove()
    }

    /// Reads from disk each time, so a second manager is a relaunch.
    private func makeManager(device: String? = nil) -> ProfileManager {
        ProfileManager(settings: SettingsStore(defaults: defaults), outputDeviceUID: device)
    }

    /// The report in #66, for a preset of the user's own and for a built-in.
    @Test(arguments: [true, false]) func editsComeBackWithThePreset(isUserPreset: Bool) {
        let manager = makeManager()
        let name = isUserPreset ? manager.addProfile(named: "Mine") : "Rock"
        manager.setActiveProfile(name: name)
        manager.setGain(5, forBandAt: 2)
        manager.addFilter(frequency: 180, gain: 3)
        manager.takeOverPreamp(-4)
        let edited = manager.currentFilters

        manager.setActiveProfile(name: "Jazz")
        #expect(!manager.isModified, "the edits followed the user to another preset")
        #expect(manager.hasUnsavedEdits(name))
        #expect(!manager.hasUnsavedEdits("Jazz"))

        manager.setActiveProfile(name: name)
        #expect(manager.currentFilters == edited)
        #expect(manager.currentPreamp == -4)
        #expect(!manager.isAutoGain)
        #expect(manager.isModified)
    }

    @Test func choosingTheActivePresetKeepsItsEdits() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        let edited = manager.currentFilters

        manager.setActiveProfile(name: "Rock")
        #expect(manager.currentFilters == edited)
    }

    @Test func revertedEditsDoNotComeBack() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        manager.setActiveProfile(name: "Jazz")
        manager.setActiveProfile(name: "Rock")
        manager.resetToActiveProfile()

        manager.setActiveProfile(name: "Jazz")
        #expect(!manager.hasUnsavedEdits("Rock"))
        manager.setActiveProfile(name: "Rock")
        #expect(!manager.isModified)
    }

    /// Tone and hand edits together, through a switch and a relaunch: reading
    /// the chain back from the tone alone used to drop the rest.
    @Test func editsMadeAlongsideToneSurvive() {
        let first = makeManager()
        first.setActiveProfile(name: "Rock")
        first.setTone(bass: 4)
        first.addFilter(frequency: 180, gain: 3)
        first.setGain(-2, forBandAt: 5)
        let edited = first.currentFilters

        let relaunched = makeManager()
        #expect(relaunched.currentFilters == edited)
        relaunched.setActiveProfile(name: "Jazz")
        #expect(relaunched.tone.isNeutral)

        let again = makeManager()
        #expect(again.hasUnsavedEdits("Rock"))
        again.setActiveProfile(name: "Rock")
        #expect(again.currentFilters == edited)
        #expect(again.tone.bass == 4)
    }

    /// Each slot can hold its own version of one preset.
    @Test func slotsKeepTheirEditsApart() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        manager.setSlot(.b)
        manager.setGain(-5, forBandAt: 2)
        manager.setActiveProfile(name: "Jazz")
        manager.setSlot(.a)
        manager.setActiveProfile(name: "Jazz")

        manager.setActiveProfile(name: "Rock")
        #expect(manager.bandFilters[2].gain == 5)
        manager.setSlot(.b)
        manager.setActiveProfile(name: "Rock")
        #expect(manager.bandFilters[2].gain == -5)
    }

    @Test func devicesKeepTheirEditsApart() {
        let manager = makeManager(device: "headphones")
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        manager.setActiveProfile(name: "Jazz")

        manager.setOutputDevice(uid: "speakers")
        #expect(!manager.hasUnsavedEdits("Rock"))
        manager.setOutputDevice(uid: "headphones")
        #expect(manager.hasUnsavedEdits("Rock"))
    }

    /// The only way to save a built-in's edits, so they move rather than copy.
    @Test func aNewPresetTakesTheEditsWithIt() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        let edited = manager.currentFilters

        manager.addProfile(named: "My Rock")
        #expect(manager.currentFilters == edited)
        #expect(!manager.isModified)
        #expect(!manager.hasUnsavedEdits("Rock"))
    }

    /// Playing or not, the copy has the edits and the original keeps them.
    @Test(arguments: [true, false]) func aDuplicateIncludesTheEdits(whileActive: Bool) throws {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        manager.addFilter(frequency: 180, gain: 3)
        manager.takeOverPreamp(-4)
        let edited = manager.currentFilters
        if !whileActive { manager.setActiveProfile(name: "Jazz") }

        let copy = try #require(manager.duplicateProfile(named: "Rock"))
        #expect(manager.activeProfileName == copy)
        #expect(manager.currentFilters == edited)
        #expect(manager.currentPreamp == -4)
        #expect(!manager.isAutoGain)
        #expect(!manager.isModified, "the edits are part of the copy, not edits to it")
        #expect(manager.hasUnsavedEdits("Rock"))
    }

    /// The trim mode is the source's, not that of whatever is playing.
    @Test func aDuplicateKeepsItsSourcesTrimMode() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setAutoGain(false)

        manager.duplicateProfile(named: "Jazz")
        #expect(manager.isAutoGain)
    }

    @Test func duplicatingAnotherPresetKeepsTheEdits() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)

        manager.duplicateProfile(named: "Jazz")
        #expect(manager.hasUnsavedEdits("Rock"))
    }

    /// The preview covers the edits; keeping it must not file the preview's
    /// chain as theirs.
    @Test func savingAnAuditionKeepsTheEditsItCovered() throws {
        let manager = makeManager()
        manager.setActiveProfile(name: "Rock")
        manager.setGain(5, forBandAt: 2)
        let edited = manager.currentFilters

        manager.beginAudition(
            EQProfile(name: "HD 600", filters: BuiltInProfiles.emptyBandChain(), preamp: -3))
        _ = try #require(manager.saveAuditionAsPreset())

        manager.setActiveProfile(name: "Rock")
        #expect(manager.currentFilters == edited)
    }

    @Test func editsFollowARename() {
        let manager = makeManager()
        let name = manager.addProfile(named: "Mine")
        manager.setGain(5, forBandAt: 2)
        manager.setActiveProfile(name: "Rock")
        manager.renameProfile(named: name, to: "Renamed")

        let relaunched = makeManager()
        relaunched.setActiveProfile(name: "Renamed")
        #expect(relaunched.bandFilters[2].gain == 5)
    }

    /// A slot left on a deleted preset moves to Flat as Flat was, not to Flat
    /// wearing the deleted preset's edits.
    @Test func deletingAPresetLeavesTheOtherSlotOnItsOwnFlat() {
        let manager = makeManager()
        manager.setActiveProfile(name: "Flat")
        manager.setGain(3, forBandAt: 0)
        let name = manager.addProfile(named: "Mine", filters: BuiltInProfiles.emptyBandChain())
        manager.setGain(9, forBandAt: 5)
        manager.setSlot(.b)
        manager.setActiveProfile(name: "Rock")
        manager.deleteProfile(named: name)

        manager.setSlot(.a)
        #expect(manager.activeProfileName == "Flat")
        #expect(manager.bandFilters[0].gain == 3, "Flat's own edits were lost")
        #expect(manager.bandFilters[5].gain == 0, "the deleted preset's edits moved to Flat")
    }

    @Test func deletingAPresetLeavesOtherDevicesOnTheirOwnFlat() {
        let manager = makeManager(device: "headphones")
        let name = manager.addProfile(named: "Mine")
        manager.setGain(9, forBandAt: 5)
        manager.setOutputDevice(uid: "speakers")
        manager.deleteProfile(named: name)

        manager.setOutputDevice(uid: "headphones")
        #expect(manager.activeProfileName == "Flat")
        #expect(!manager.isModified)
    }

    /// A later preset of the same name must not inherit a deleted one's edits.
    @Test(arguments: [true, false]) func deletingForgetsTheEdits(whileActive: Bool) {
        let manager = makeManager()
        let name = manager.addProfile(named: "Mine")
        manager.setGain(5, forBandAt: 2)
        if !whileActive { manager.setActiveProfile(name: "Rock") }
        manager.deleteProfile(named: name)
        #expect(SettingsStore(defaults: defaults).deviceStates[""]?.edits[name] == nil)

        manager.setActiveProfile(name: "Flat")
        manager.addProfile(named: name)
        manager.setActiveProfile(name: "Rock")
        #expect(!manager.hasUnsavedEdits(name))
    }
}
