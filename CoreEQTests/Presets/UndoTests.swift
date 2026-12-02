import Foundation
import Testing

/// Undo takes back a gesture, wherever it was made, and never more than that.
@MainActor final class UndoTests {
    private let store: TemporaryDefaults
    private let manager: ProfileManager
    private var time: TimeInterval = 0

    init() throws {
        store = try #require(TemporaryDefaults())
        manager = ProfileManager(
            settings: SettingsStore(defaults: store.values), outputDeviceUID: "headphones")
        manager.now = { [unowned self] in time }
        manager.setActiveProfile(name: "Rock")
    }

    isolated deinit {
        store.remove()
    }

    private var undo: UndoManager { manager.undoManager }

    @Test func aDragIsOneStep() {
        let saved = manager.currentFilters
        for gain in stride(from: 0.5, through: 6, by: 0.5) {
            time += 0.02
            manager.setGain(gain, forBandAt: 9)
        }
        let edited = manager.currentFilters

        undo.undo()
        #expect(manager.currentFilters == saved)
        #expect(!undo.canUndo)
        undo.redo()
        #expect(manager.currentFilters == edited)
        #expect(!undo.canRedo)
    }

    @Test func aPauseOrAnotherControlStartsANewStep() {
        manager.setGain(3, forBandAt: 9)
        time += 5
        manager.setGain(6, forBandAt: 9)
        manager.setGain(-6, forBandAt: 8)

        let untouched = manager.profile(named: "Rock")?.bandFilters[8].gain
        undo.undo()
        #expect(manager.bandFilters[8].gain == untouched)
        #expect(manager.bandFilters[9].gain == 6)
        undo.undo()
        #expect(manager.bandFilters[9].gain == 3)
    }

    @Test func aDeletedBandComesBackWithItsValues() throws {
        let id = try #require(manager.addFilter(frequency: 180, gain: 3, q: 2))
        let before = manager.currentFilters
        manager.removeFilter(id: id)

        undo.undo()
        #expect(manager.currentFilters == before)
        #expect(manager.freeFilters.contains { $0.id == id })
    }

    @Test func revertCanBeUndone() {
        manager.setTone(bass: 4)
        manager.takeOverPreamp(-7)
        let edited = manager.currentFilters
        manager.resetToActiveProfile()

        undo.undo()
        #expect(manager.currentFilters == edited)
        #expect(manager.tone.bass == 4)
        #expect(manager.currentPreamp == -7)
        #expect(!manager.isAutoGain)
    }

    /// Auto going off and the value changing are one hand on one slider.
    @Test func takingOverThePreampIsOneStep() {
        manager.takeOverPreamp(-7)
        undo.undo()
        #expect(manager.isAutoGain)
        #expect(!manager.isModified)
        #expect(!undo.canUndo)
    }

    @Test func undoGoesBackToThePresetItWasMadeOn() {
        manager.setGain(6, forBandAt: 9)
        manager.setActiveProfile(name: "Jazz")
        manager.setGain(-6, forBandAt: 9)
        let jazz = manager.currentFilters

        undo.undo()
        #expect(manager.activeProfileName == "Jazz")
        #expect(!manager.isModified, "the two presets' edits were one step")
        undo.redo()
        manager.setActiveProfile(name: "Rock")
        undo.undo()
        #expect(manager.activeProfileName == "Jazz")
        undo.undo()
        #expect(manager.activeProfileName == "Rock")
        #expect(!manager.isModified)
        undo.redo()
        undo.redo()
        #expect(manager.currentFilters == jazz)
    }

    @Test func undoGoesBackToTheSlotItWasMadeIn() {
        manager.setGain(6, forBandAt: 9)
        manager.setSlot(.b)

        undo.undo()
        #expect(manager.abSlot == .a)
        #expect(!manager.isModified)
        manager.setSlot(.b)
        #expect(manager.bandFilters[9].gain == 6, "undoing in A changed B")
    }

    /// Back to the sound before the edit, which after saving is an edit itself.
    @Test func undoAfterSavingRestoresTheOlderSound() {
        manager.addProfile(named: "Mine")
        let original = manager.currentFilters
        manager.setGain(6, forBandAt: 9)
        manager.saveChangesToActiveProfile()

        undo.undo()
        #expect(manager.currentFilters == original)
        #expect(manager.isModified)
    }

    @Test func aChangeOfNothingIsNotAStep() {
        manager.setGain(manager.bandFilters[9].gain, forBandAt: 9)
        manager.resetToActiveProfile()
        #expect(!undo.canUndo)
    }

    @Test func aPreviewIsNotAStep() {
        manager.beginAudition(
            EQProfile(name: "HD 600", filters: BuiltInProfiles.emptyBandChain(), preamp: -3))
        manager.setGain(6, forBandAt: 9)
        manager.endAudition()
        #expect(!undo.canUndo)
    }

    /// Steps refer to a preset by name and belong to one device's sound.
    @Test(arguments: ["device", "rename", "delete", "new"])
    func stepsWithNothingToGoBackToAreForgotten(after change: String) {
        manager.addProfile(named: "Mine")
        manager.setGain(6, forBandAt: 9)
        #expect(undo.canUndo)
        switch change {
        case "device": manager.setOutputDevice(uid: "speakers")
        case "rename": manager.renameProfile(named: "Mine", to: "Renamed")
        case "delete": manager.deleteProfile(named: "Mine")
        default: manager.addProfile()
        }
        #expect(!undo.canUndo)
    }
}
