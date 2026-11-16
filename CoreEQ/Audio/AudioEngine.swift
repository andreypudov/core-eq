import AppKit
import AudioToolbox
import Combine
import CoreAudio
import Foundation
import os

/// Owns the system-wide audio path.
///
/// CoreEQ intercepts system audio with a Core Audio process tap (macOS 14.2+):
/// a global tap with `muteBehavior = .mutedWhenTapped` silences every other
/// process's output at the hardware while delivering their mixed audio to us.
/// The tap and the current default output device are combined into a private
/// aggregate device, and an IO proc on that aggregate reads the tapped audio,
/// runs it through `EQProcessor`, and writes it back out — so the only audio
/// reaching the speakers is the equalized signal.
///
/// The engine rebuilds itself when the default output device changes, when the
/// sample rate changes, and after wake from sleep.
@MainActor
final class AudioEngine: ObservableObject {
    enum Status: Equatable {
        case stopped
        case running(deviceName: String)
        /// Not started, because the permission has not been given. Not a
        /// failure: it does not count against the retries, and the surfaces
        /// show the permission prompt rather than an error.
        case awaitingPermission
        /// `summary` is a few words, for surfaces that cannot afford a sentence
        /// — a menu is as wide as its widest item. `message` says what to
        /// change, and is what every surface with room for it shows.
        case failed(summary: String, message: String)
        /// Not running, because another process has taken the output device and
        /// macOS had nowhere CoreEQ can follow. Not a failure: nothing is wrong
        /// and there is nothing to change, so the switch stays available, and the
        /// path comes back by itself when the device is released.
        case heldExclusively(ExclusiveAccess.Hold)

        var description: String {
            switch self {
            case .stopped:
                return String(localized: "CoreEQ isn’t running.", comment: "Engine status")
            case .running(let deviceName):
                return String(
                    localized: "Equalizing the sound on “\(deviceName)”.",
                    comment: "Engine status: the output device being equalized")
            case .awaitingPermission:
                return String(
                    localized: "Waiting for permission to reach the sound.",
                    comment: "Engine status")
            case .failed(_, let message):
                return message
            case .heldExclusively(let hold):
                return hold.message
            }
        }

        /// A few words for surfaces that cannot afford a sentence.
        var summary: String? {
            switch self {
            case .stopped, .running, .awaitingPermission: return nil
            case .failed(let summary, _): return summary
            case .heldExclusively(let hold): return hold.summary
            }
        }
    }

    @Published private(set) var status: Status = .stopped

    #if DEBUG
    /// Shows a status without starting anything, so the window can be
    /// rendered as it looks in each state. For snapshots only.
    func showStatusForSnapshot(_ status: Status) {
        self.status = status
    }

    /// Shows an answer about the audio permission without asking macOS. For
    /// snapshots only.
    func showTapAccessForSnapshot(_ access: TapAccess) {
        tapAccess = access
    }
    #endif

    @Published private(set) var tapAccess: TapAccess = .unknown

    /// Rate assumed before a device has reported one. Only ever seen during
    /// launch, and replaced as soon as the aggregate device exists.
    static let defaultSampleRate = 44_100.0

    /// Nominal sample rate of the active aggregate device. The response curve
    /// uses it so the drawn filters match what the processor actually renders.
    @Published private(set) var sampleRate = AudioEngine.defaultSampleRate

    /// What the engine actually settled on, for the diagnostics report.
    ///
    /// Published rather than queried because the Settings window is a separate
    /// scene that cannot reach the engine, and because these are decisions
    /// rather than device facts — nothing outside the engine can rediscover
    /// which tap it got or where it decided to put the channels.
    @Published private(set) var diagnostics: DiagnosticsReport.Engine?

    /// Whether the EQ is actually shaping audio: switched on *and* running.
    ///
    /// The one question the UI should ask about appearance. "Switched off" and
    /// "cannot run on this device" differ in how they are fixed, not in what
    /// they mean for the sound, so a control drawn at full strength in either
    /// case claims something untrue. Deriving this rather than forcing
    /// `isEnabled` off keeps the two apart where they do differ: the switch
    /// still holds what the user asked for, and asking for it back is still the
    /// way out.
    var isProcessing: Bool {
        Self.isProcessing(
            status: status, isEnabled: isEnabled, isPausedForRecording: isPausedForRecording)
    }

    /// The same question, asked of values rather than of the engine.
    ///
    /// `@Published` emits in `willSet`, so a subscriber reading these properties
    /// back is reading the value being replaced. Anything reacting to a change
    /// has to answer from what Combine handed it, and this is how.
    nonisolated static func isProcessing(
        status: Status, isEnabled: Bool, isPausedForRecording: Bool = false
    ) -> Bool {
        guard isEnabled, !isPausedForRecording, case .running = status else { return false }
        return true
    }

    /// Whether CoreEQ has stepped aside because a recording is capturing system
    /// audio. See `RecordingDetection`.
    ///
    /// Published, unlike `isIdle`, because this one the user has to be told
    /// about. Idling is invisible — the next sound is equalized — but a pause
    /// for a recording leaves the sound unequalized for as long as the
    /// recording runs, and an equalizer that stops for no visible reason reads
    /// as broken.
    @Published private(set) var isPausedForRecording = false

    /// Another process holding an output device to itself. See `ExclusiveAccess`.
    ///
    /// Separate from `status` because the two are independent: the usual case is
    /// CoreEQ running correctly on the device macOS moved to, while the player's
    /// sound goes straight to the device it holds.
    @Published private(set) var exclusiveHold: ExclusiveAccess.Hold?

    /// Whether asking for the equalizer to be on can achieve anything.
    ///
    /// False while the engine cannot run at all — an output device it has to
    /// refuse, say. Switching on then changes a stored preference and nothing
    /// else, so the switch is disabled rather than left to report a state the
    /// sound does not have.
    var canProcess: Bool { Self.canProcess(status: status) }

    /// Whether the tap has delivered anything but silence since it started.
    ///
    /// Read on demand rather than published. It changes once, on the render
    /// thread, and the only thing that wants it is a diagnostics report being
    /// drawn — publishing it would mean waking the UI for a fact nobody is
    /// looking at.
    var hasReceivedAudio: Bool { processor.observed.hasReceivedAudio }

    /// The widest interval the render path has spent filtering at a rate the
    /// device was not using. Nil when there has been none, which is every
    /// measurement so far.
    /// How long the current audio path has been up. Nil when it is not.
    ///
    /// What gives "no audio seen" its meaning: after three seconds it says
    /// nothing at all, and after twenty minutes it says a great deal.
    var uptime: TimeInterval? { startedAt.map { -$0.timeIntervalSinceNow } }

    /// What has made the engine rebuild itself this session.
    var restarts: DiagnosticsReport.Restarts {
        DiagnosticsReport.Restarts(
            count: restartCount,
            lastReason: lastRestartReason,
            since: lastRestartAt.map { -$0.timeIntervalSinceNow })
    }

    /// The loudest thing the chain has produced, and whether any of it did not
    /// fit.
    var level: DiagnosticsReport.Level {
        DiagnosticsReport.Level(
            peak: processor.observed.peakLevel,
            clippedSamples: processor.observed.clippedSamples,
            sourcePeak: processor.observed.sourcePeakLevel)
    }

    /// Whether the audio device has been let go, and the history of that.
    var idling: DiagnosticsReport.Idling {
        DiagnosticsReport.Idling(
            isIdle: isIdle,
            isPausedForRecording: isPausedForRecording,
            isEnabled: settings.pausesWhenSilent,
            releases: idleCount,
            totalSeconds: totalIdle + (idleSince.map { -$0.timeIntervalSinceNow } ?? 0))
    }

    var rateWindow: RateWindow.Measurement? {
        let trace = processor.rateTrace.snapshot()
        return RateWindow.widest(
            RateWindow.readings(trace.cycles, ticksPerSecond: RateTrace.ticksPerSecond))
    }

    /// Whether what stands between the user and their equalizer is the
    /// permission, rather than anything about their device.
    ///
    /// True when the permission has not been asked for, was refused, or is an
    /// entry an update left behind. Declining otherwise leaves the app running
    /// with an error saying the audio was not allowed — accurate, and useless.
    /// This is what swaps that for a screen saying what to do.
    var needsAudioPermission: Bool { tapAccess.needsAction }

    /// As `canProcess`, from a status rather than from the engine. See
    /// `isProcessing(status:isEnabled:)`.
    nonisolated static func canProcess(status: Status) -> Bool {
        switch status {
        case .failed, .awaitingPermission: return false
        case .stopped, .running, .heldExclusively: return true
        }
    }

    /// Global bypass. When false the engine keeps running but passes audio
    /// through untouched, so toggling is instant and glitch-free.
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            processor.setBypassed(!isEnabled)
            settings.isEnabled = isEnabled
            // Acted on at once rather than at the next poll, in both
            // directions: switching off should let go of the machine
            // immediately, and switching back on should not wait half a second
            // to start working.
            evaluateIdleState()
        }
    }

    /// Live spectrum of the played-back audio, driving the response plot's
    /// backdrop. Fed by `processor` from the render thread.
    let spectrum: SpectrumAnalyzer

    private let processor = EQProcessor()
    private let settings: SettingsStore
    private lazy var exclusiveAccessMonitor = ExclusiveAccessMonitor { [weak self] in
        self?.updateExclusiveHold()
    }
    private let logger = Logger(subsystem: "com.andreypudov.coreeq", category: "AudioEngine")

    private var tapIDs: [AudioObjectID] = []
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    /// The same property on the output device itself, and the device it is on.
    private var deviceRateListener: AudioObjectPropertyListenerBlock?
    private var deviceRateListenedID = AudioObjectID(kAudioObjectUnknown)
    /// The rate the current audio path was built at. A different one reported
    /// by either device means the path has to be built again. See
    /// `rebuildIfRateMoved(to:)`.
    private var pathSampleRate: Double = 0
    /// The quiet period after a rate notification, restarted by each new one.
    private var rateSettle: DispatchWorkItem?
    private var rateTraceDump: DispatchWorkItem?

    /// When the engine last came up, and what has made it come up again.
    ///
    /// Deliberately outside the diagnostics snapshot, which is rebuilt by every
    /// start and would therefore always report a fresh engine that had never
    /// restarted. These survive teardown because the question they answer is
    /// about the session, not about this instance of the audio path: an echo
    /// after waking, or audio arriving twice, is the shape of a state change
    /// that left something behind, and a restart is the state change.
    private var startedAt: Date?
    private var restartCount = 0
    private var lastRestartReason: String?
    private var lastRestartAt: Date?
    private var streamConfigListener: AudioObjectPropertyListenerBlock?
    private var wakeObserver: (any NSObjectProtocol)?
    private var activationObserver: (any NSObjectProtocol)?
    /// A rebuild that has been scheduled but has not run yet.
    ///
    /// Nil means none is pending, and that has to stay true: it is read as a
    /// "mid-transition" flag, not just as something to cancel. It was cancelled
    /// but never cleared once, and the stale reference made the engine believe a
    /// restart was permanently in flight — which silently disabled idling for
    /// every session, because the device-change listener fires once at launch.
    /// Cleared in all three places it can end: cancelled by `start`, cancelled
    /// by `stop`, and completed by its own work item.
    private var pendingRestart: DispatchWorkItem?
    private var capturePoll: DispatchWorkItem?
    /// When the IO proc last started. Nil while it is stopped.
    private var ioStartedAt: Date?
    private var idlePoll: DispatchWorkItem?

    /// What tells the engine that audio is starting, so a resume is not waiting
    /// on a timer.
    ///
    /// Push, not poll, because the delay before CoreEQ starts processing again
    /// is heard: at a half-second poll roughly a second of audio played
    /// unequalized, which was reported as very noticeable. The device itself
    /// needs about 90 ms to deliver its first buffer after `AudioDeviceStart`,
    /// so anything above that is the app's own dithering.
    ///
    /// Measurement ruled out the obvious property.
    /// `kAudioProcessPropertyIsRunningOutput` sends no notifications at all —
    /// attached to every process, it never fired once — and sweeping every
    /// process by hand costs 6 ms a pass, far too much to do often.
    /// `kAudioDevicePropertyDeviceIsRunningSomewhere` does notify, costs 0.05 ms
    /// to read, and is false while CoreEQ is idle, so it says exactly what is
    /// wanted: somebody else is using this device.
    ///
    /// A process merely appearing in the audio process list is not enough, though
    /// it arrives about 80 ms sooner. See "When the IO proc runs" in INTERNALS.org.
    private var deviceRunningListener: AudioObjectPropertyListenerBlock?
    /// The device the aggregate is built around, which is what the running
    /// listener watches — not the aggregate, whose own state is CoreEQ's.
    private var outputDeviceID = AudioObjectID(kAudioObjectUnknown)

    /// Whether the audio path has been released because nothing was playing.
    ///
    /// Deliberately *not* part of `Status`. From the user's side nothing has
    /// changed — CoreEQ is on, and the next sound will be equalized — so the
    /// menu bar icon must go on saying so. An idle engine that reported itself
    /// stopped would blink the icon off every time a room went quiet.
    private(set) var isIdle = false
    private var idleCount = 0
    private var idleSince: Date?
    private var totalIdle: TimeInterval = 0
    /// Whether a tap has been seen delivering audio in this session.
    ///
    /// Not persisted. A permission can be withdrawn between launches, and the
    /// cost of proving it again is a moment of unprocessed audio — far less than
    /// the cost of trusting a stale yes and muting the Mac.
    private var captureProven = false
    private var retryCount = 0

    /// What TCC said at the last start, so that the answer to CoreEQ's own
    /// request can be told apart from no change at all.
    private var lastTCCAnswer: AudioCapturePermission.Answer?

    /// The last answer from `RecordingDetection`, and whether a sweep for the
    /// next one is under way. The sweep costs 14 ms, up to 40, so it runs on its
    /// own queue and the idle evaluation reads the last answer rather than
    /// waiting for a new one.
    private var isRecordingSystemAudio = false
    private var isCheckingForRecording = false
    private let recordingCheckQueue = DispatchQueue(
        label: "com.andreypudov.coreeq.recording-check", qos: .utility)

    private static let maxRetries = 3

    init(settings: SettingsStore) {
        self.settings = settings
        self.isEnabled = settings.isEnabled
        // Two steps because the provider closes over `self`: the analyzer has to
        // exist before there is a `self` to hand it.
        self.spectrum = SpectrumAnalyzer(
            buffer: processor.spectrumBuffer,
            sampleRate: { AudioEngine.defaultSampleRate }
        )
        processor.setBypassed(!settings.isEnabled)
        spectrum.setSampleRateProvider { [weak self] in
            self?.sampleRate ?? AudioEngine.defaultSampleRate
        }
    }

    // MARK: - Lifecycle

    func start() {
        pendingRestart?.cancel()
        pendingRestart = nil
        let tcc = AudioCapturePermission.preflight()
        lastTCCAnswer = tcc
        if tcc == nil {
            // Without TCC to ask, the verdict belongs to the attempt that
            // produced it. Carrying it into the next one would leave the app
            // reporting a refusal it is in the middle of retrying.
            if tapAccess == .denied { tapAccess = .unknown }
        } else {
            tapAccess = TapAccess.resolve(tcc: tcc, proof: nil)
        }
        // Before the attempt, not after it. These two outlive any single
        // aggregate device — that is the point of them — and installing them at
        // the end of `startEngine` meant a start that threw never installed
        // them at all. Refusing an unsupported output device does throw, and
        // deliberately does not retry, so the engine was left with no way to
        // learn that the user had switched to a device it could serve: the
        // failure was permanent in the strong sense, until the app was
        // relaunched. Installed here, a device change always gets a hearing.
        installDefaultDeviceListenerIfNeeded()
        installWakeObserverIfNeeded()
        installActivationObserverIfNeeded()
        exclusiveAccessMonitor.start()
        updateExclusiveHold()
        // No tap until the answer is yes. Creating one is what raises the macOS
        // prompt, and raising it at launch asks before CoreEQ has said what the
        // permission is for; after a refusal a tap only delivers silence.
        if tcc == .notDetermined || tcc == .denied {
            awaitPermission()
            return
        }
        do {
            noteIdleEnded()
            isIdle = false
            try startEngine()
            retryCount = 0
            isPausedForRecording = false
            scheduleIdleCheck()
        } catch {
            teardownEngine()
            let message = error.localizedDescription
            // The error itself, not its message: the message is for the person
            // and may be translated, the error names the Core Audio operation.
            logger.error("Engine start failed: \(String(describing: error), privacy: .public)")
            diagnostics = nil
            // The device the user chose is held, and the one macOS moved to is
            // not one CoreEQ can use. That device is not what needs changing, so
            // its error would send someone off to fix the wrong thing.
            if let exclusiveHold, exclusiveHold.wasOutput {
                status = .heldExclusively(exclusiveHold)
                return
            }
            // Only a signal when TCC cannot be asked. Measured, a refusal does
            // not make tap creation fail, so with TCC's answer in hand an error
            // here is some other fault and must not be called a refusal.
            if error is TapUnavailable, !AudioCapturePermission.isAvailable {
                tapAccess = .denied
            }
            status = .failed(summary: Self.summary(for: error), message: message)
            let isPermanent = (error as? UnusableOutputDevice)?.isPermanent ?? false
            if !isPermanent, retryCount < Self.maxRetries {
                retryCount += 1
                scheduleRestart(after: 3.0, reason: "retry \(retryCount) after failure")
            }
        }
    }

    /// Stops for good, as opposed to the teardown a restart does.
    ///
    /// The system observers have to come off here. They outlive any single
    /// aggregate device — that is the point of them — so left installed they
    /// would answer the next device change or wake by starting an engine the app
    /// has already shut down, which on quit means building a tap during
    /// termination.
    func stop() {
        pendingRestart?.cancel()
        pendingRestart = nil
        clearRateSettle()
        idlePoll?.cancel()
        idlePoll = nil
        removeSystemObservers()
        teardownEngine()
        diagnostics = nil
        startedAt = nil
        isIdle = false
        isPausedForRecording = false
        status = .stopped
    }

    /// Builds the audio path again, so the tap takes the excluded apps as they
    /// now are.
    ///
    /// When is decided, and tested, in `AppExclusion.rebuildsOnChange`.
    ///
    /// A rebuild is the tested route, the same one an output change takes, and
    /// costs a moment of audio only when someone has just edited the list.
    func reloadExcludedApps() {
        var isRunning = false
        var hasFailed = false
        switch status {
        case .running: isRunning = true
        case .failed: hasFailed = true
        case .stopped, .awaitingPermission, .heldExclusively: break
        }
        guard AppExclusion.rebuildsOnChange(isRunning: isRunning, hasFailed: hasFailed) else {
            return
        }
        scheduleRestart(after: 0, reason: "excluded apps changed")
    }

    func apply(filters: [EQFilter]) {
        processor.setFilters(filters)
    }

    func apply(preamp: Double) {
        processor.setPreamp(preamp)
    }

    // MARK: - Engine assembly

    /// Builds the whole audio path, or throws having built none of it.
    ///
    /// Deliberately a sequence of named steps rather than one procedure: each
    /// one is a place the path has actually broken, and the order matters more
    /// than any individual call. In particular the device is refused *before*
    /// the tap exists, because the tap is what mutes the machine.
    private func startEngine() throws {
        teardownEngine()

        let device = try resolveOutputDevice()
        try refuseUnusableDevice(device)

        let excludedApps = AppExclusion.isAvailable ? settings.excludedBundleIDs : []
        tapExcludedApps = Set(excludedApps)
        let taps = try makeTaps(for: device, excludingApps: excludedApps)
        tapIDs = taps.map(\.id)

        aggregateID = try makeAggregate(around: device, taps: taps)
        try refuseAggregateWithoutOutput(aggregateID, deviceName: device.name)

        let rate = try nominalSampleRate(of: aggregateID)
        processor.setSampleRate(rate)
        sampleRate = rate
        pathSampleRate = rate

        let layout = OutputPlan.layout(
            forTaps: taps,
            deviceChannels: AudioDevices.outputChannelCount(of: device.id),
            preferredStereo: AudioDevices.preferredStereoPair(of: device.id),
            inputBuffers: AudioDevices.inputBufferChannels(of: device.id).count)
        processor.setOutputLayout(layout)

        try createIOProc(on: aggregateID)
        installDeviceRunningListener(on: device.id)

        // Only the two tied to this aggregate. The device and wake observers are
        // installed by `start()`, so that they exist even when this throws.
        installSampleRateListener()
        installDeviceRateListener(on: device.id)
        installStreamConfigurationListener()

        diagnostics = DiagnosticsReport.Engine(
            status: "running",
            deviceName: device.name,
            sampleRate: rate,
            tapChannels: layout.tapChannels,
            isDeviceBound: taps[0].isDeviceBound,
            boundStream: taps[0].stream,
            destinations: layout.destinations,
            aggregateChannels: AudioDevices.outputChannelCount(of: aggregateID),
            tapBufferIndex: layout.tapBufferIndex,
            routedChannels: layout.routedChannels,
            tapCount: taps.count,
            isMuting: captureProven,
            excludedApps: excludedApps
        )

        processor.resetAudioObservation()
        processor.isProvingCapture = !captureProven

        // A started IO proc with no audio gets no callbacks, and on real hardware
        // a player taking the device then waits 14 s. So it starts only for audio.
        // See "When the IO proc runs" in INTERNALS.org.
        let verdict = IdlePolicy.evaluate(
            isRunning: false, silentSeconds: 0,
            isAnythingPlaying: AudioDevices.isRunningSomewhere(device.id),
            isEnabled: isEnabled, isCaptureProven: captureProven,
            pausesWhenSilent: settings.pausesWhenSilent,
            stepsAsideForRecording: settings.pausesWhileRecording && isRecordingSystemAudio,
            isOutputHeld: exclusiveHold?.deviceID == device.id)
        if verdict == .resume {
            try check(AudioDeviceStart(aggregateID, ioProcID), "starting the aggregate device")
            ioStartedAt = Date()
            startProvingCapture()
        } else {
            noteIdleStarted(reason: "nothing to do, so the new path is not started")
        }

        startedAt = Date()
        status = .running(deviceName: device.name)
        logger.info("Engine running on \(device.name, privacy: .public)")
    }

    /// The output device everything is built around.
    private struct OutputDevice {
        let id: AudioDeviceID
        let uid: String
        let name: String
    }

    /// Reads the current default output through `AudioDevices`, which is the one
    /// place these properties are read, and turns "no device" into an error
    /// rather than a nil that has to be handled six lines later.
    private func resolveOutputDevice() throws -> OutputDevice {
        guard let id = AudioDevices.defaultOutputDeviceID() else {
            throw CoreAudioError(
                status: OSStatus(kAudioHardwareBadDeviceError),
                operation: "reading the default output device")
        }
        guard let uid = AudioDevices.persistentID(of: id) else {
            throw CoreAudioError(
                status: OSStatus(kAudioHardwareBadDeviceError), operation: "reading the device UID")
        }
        return OutputDevice(
            id: id, uid: uid,
            name: AudioDevices.name(of: id)
                ?? String(localized: "Unknown Device", comment: "An output device without a name"))
    }

    /// Core Audio will not nest one aggregate device inside another, and it does
    /// not say so. Handed an Aggregate or Multi-Output Device as a sub-device,
    /// `AudioHardwareCreateAggregateDevice` still returns noErr — it silently
    /// drops the sub-device, leaving an aggregate with no active sub-devices and
    /// no output streams at all. `AudioDeviceStart` then succeeds on that empty
    /// device and the IO proc runs normally, handed real tapped audio and an
    /// output buffer list with zero buffers, so `EQProcessor.render` writes
    /// nowhere and every stage no-ops in silence.
    ///
    /// Meanwhile the tap goes on muting every other process at the hardware. The
    /// result is a completely silent Mac while the app reports that it is
    /// working, and bypass does not rescue it because bypass does not release
    /// the tap. Refusing here — before the tap exists — is what keeps a
    /// configuration CoreEQ cannot serve from taking the machine's audio down
    /// with it.
    private func refuseUnusableDevice(_ device: OutputDevice) throws {
        guard AudioDevices.isAggregate(device.id) else { return }
        throw UnusableOutputDevice.aggregateDevice(name: device.name)
    }

    /// The taps this device needs, and the permission fact that follows.
    private func makeTaps(
        for device: OutputDevice, excludingApps excludedApps: [String]
    ) throws -> [AssembledTap] {
        // Tap every process except our own output, otherwise the equalized
        // signal we play back would be captured again as a feedback loop. No
        // tap at all is better than one that hears itself: the start fails and
        // is retried, and the Mac plays unprocessed in the meantime.
        guard let selfObject = SelfExclusion.validated(try? processObjectID(for: getpid()))
        else { throw SelfExclusionUnavailable() }
        let excluded = [selfObject]

        let factory = LiveTapFactory(
            outputUID: device.uid, excluded: excluded, excludedApps: excludedApps,
            muteBehavior: captureProven ? .mutedWhenTapped : .unmuted)
        defer {
            // Without TCC to ask, whether a tap was ever created is the only
            // evidence about the permission, and it is true whether or not the
            // engine went on to start. With TCC it is no evidence at all: a tap
            // is created just the same after a refusal.
            if factory.didCreateATap, !AudioCapturePermission.isAvailable { tapAccess = .granted }
        }

        let taps = try TapAssembly.taps(
            forStreams: AudioDevices.outputStreamChannelCounts(of: device.id), using: factory)
        let channels = taps.reduce(0) { $0 + $1.channels }
        logger.info(
            "Taps: \(taps.count, privacy: .public), \(channels, privacy: .public) channels")
        return taps
    }

    /// The private aggregate that carries the device and the taps together.
    private func makeAggregate(
        around device: OutputDevice, taps: [AssembledTap]
    ) throws
        -> AudioObjectID
    {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "CoreEQ Aggregate",
            kAudioAggregateDeviceUIDKey:
                "\(AudioDevices.coreEQAggregateUIDPrefix)\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            // One entry per tap. A device presenting several output streams needs
            // one tap each, and the aggregate carries them all.
            kAudioAggregateDeviceTapListKey: taps.map { tap in
                [
                    kAudioSubTapUIDKey: tap.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            },
        ]
        var id = AudioObjectID(kAudioObjectUnknown)
        try check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &id),
            "creating the aggregate device")
        return id
    }

    /// The invariant the guard above cannot cover: an aggregate reporting
    /// success is not evidence that it has anywhere to put audio, and running an
    /// IO proc against one that does not is indistinguishable from working, from
    /// the inside.
    private func refuseAggregateWithoutOutput(_ id: AudioObjectID, deviceName: String) throws {
        guard !AudioDevices.hasOutputChannels(id) else { return }
        throw UnusableOutputDevice.noOutputStreams(name: deviceName)
    }

    /// Creates the IO proc without starting it. `startEngine` decides that.
    private func createIOProc(on aggregate: AudioObjectID) throws {
        var id: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&id, aggregate, nil, Self.ioBlock(for: processor)),
            "creating the IO proc")
        ioProcID = id
    }

    /// The block Core Audio calls on its realtime IO thread.
    ///
    /// `nonisolated`, and a separate function, for one reason: a closure written
    /// inline in `startEngine` is formed inside a `@MainActor` type and inherits
    /// that isolation, so the compiler emits an executor check at every call.
    /// Core Audio then calls it from `com.apple.audio.IOThread.client`, the
    /// check fails, and `dispatch_assert_queue` traps the process the moment
    /// audio starts flowing. Swift 5 emitted no such check, which is why this
    /// only became a crash on the move to Swift 6 — the code had always been
    /// wrong about which thread it runs on, and the language started saying so.
    ///
    /// Building it here, outside the actor, is what makes it nonisolated. It
    /// cannot be fixed by marking the inline closure `@Sendable`: that was
    /// tried, it compiles, and it still traps.
    private nonisolated static func ioBlock(for processor: EQProcessor) -> AudioDeviceIOBlock {
        { now, input, _, output, _ in
            processor.render(input: input, output: output, now: now)
        }
    }

    private func teardownEngine() {
        capturePoll?.cancel()
        capturePoll = nil
        clearRateSettle()

        if let sampleRateListener, aggregateID != kAudioObjectUnknown {
            var addr = propertyAddress(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(aggregateID, &addr, .main, sampleRateListener)
        }
        sampleRateListener = nil

        if let deviceRateListener, deviceRateListenedID != kAudioObjectUnknown {
            var addr = propertyAddress(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(
                deviceRateListenedID, &addr, .main, deviceRateListener)
        }
        deviceRateListener = nil
        deviceRateListenedID = AudioObjectID(kAudioObjectUnknown)

        if let streamConfigListener, aggregateID != kAudioObjectUnknown {
            var addr = propertyAddress(
                kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(aggregateID, &addr, .main, streamConfigListener)
        }
        streamConfigListener = nil

        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }

        for tap in tapIDs where tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
        tapIDs = []
    }

    /// How often to look for the first sample.
    private static let capturePollInterval: TimeInterval = 0.25

    /// How often the idle decision is revisited when nothing has told us to.
    ///
    /// A backstop, not the mechanism: `deviceRunningListener` is what makes resuming
    /// prompt, and this only catches anything they miss. Slow on purpose — going
    /// idle a couple of seconds late costs nothing against a thirty second
    /// threshold, and a timer that fires rarely is a timer that costs no
    /// battery.
    private static let idlePollInterval: TimeInterval = 2.0

    /// How long the tap may deliver nothing *while something else is playing*
    /// before the engine says it is not capturing.
    ///
    /// Six seconds, not two. "Playing" means a process holds the output open,
    /// not that sound is flowing, and a player can open the device well before
    /// it sends anything: measured, sound arrived 1.3 s after a two-second limit
    /// had already called the permission refused, and the window showed the
    /// permission screen over an app that was working. A refused permission is
    /// a lasting state, so waiting longer to say so costs nothing; saying it
    /// wrongly sends someone to System Settings to fix what is not broken.
    private static let silenceWhilePlayingLimit: TimeInterval = 6

    /// Waits for evidence that the tap is delivering, then mutes.
    ///
    /// Until the first sample arrives the tap is unmuted and the render path
    /// writes nothing, so the Mac sounds exactly as it would without CoreEQ. The
    /// equalizer is not applied during that window, which is the price of not
    /// muting a machine we might not be able to capture from.
    ///
    /// The engine is rebuilt rather than the live tap being modified. A tap's
    /// description is writable in principle, but a rebuild uses only operations
    /// already proven to work here, and it happens once per session.
    ///
    /// A muted tap is watched too, until its own first sample. Every rebuild
    /// makes a new tap, muted on the strength of the session's proof, and that
    /// proof can go stale — a permission withdrawn while CoreEQ runs, with no
    /// TCC to ask. Such a tap delivers nothing while muting everything else, so
    /// failing the same test an unmuted tap fails withdraws the proof and
    /// rebuilds unmuted. What to do with each verdict is
    /// `CaptureProof.response(to:isMuting:)`.
    ///
    /// Whether the running tap mutes is `captureProven`: it is read when the
    /// tap is made, and every change to it is followed by a rebuild.
    private func startProvingCapture(silentWhilePlaying: TimeInterval = 0) {
        capturePoll?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ioProcID != nil, !self.isIdle else { return }

            let (verdict, silent) = CaptureProof.evaluate(
                hasReceivedAudio: self.processor.observed.hasReceivedAudio,
                // A process holding a device is playing, and no tap can hear it.
                // That silence says nothing about this tap.
                isAnythingPlaying: self.exclusiveHold == nil
                    && AudioDevices.isAnyProcessPlayingOutput(
                        excluding: self.tapExcludedProcess, ignoringCapturing: true,
                        ignoringApps: self.tapExcludedApps),
                silentWhilePlaying: silentWhilePlaying,
                interval: Self.capturePollInterval,
                limit: Self.silenceWhilePlayingLimit)

            switch CaptureProof.response(to: verdict, isMuting: self.captureProven) {
            case .keepWatching, .report:
                break
            case .mute:
                self.logger.info("Tap is delivering audio; muting and restarting to process it")
                self.captureProven = true
                self.start()
                return
            case .confirm:
                self.capturePoll = nil
                return
            case .unmute:
                // The Mac is silent: every other process is muted at the
                // hardware and nothing is arriving to replace it. Unmuted, the
                // next tap either proves itself or is reported as not
                // receiving, which is the failure an equalizer is allowed.
                self.logger.error(
                    "Audio is playing but the muted tap is silent; unmuting and proving it again")
                self.captureProven = false
                self.start()
                return
            }

            // Once per attempt: the status leaves `.running` when this fires, and
            // only a fresh start puts it back.
            if verdict == .notCapturing, case .running = self.status {
                // Audio is playing and none of it is reaching the tap. Say so,
                // and leave the sound alone — the tap is unmuted, so the only
                // thing wrong is that CoreEQ is not equalizing.
                self.logger.error("Audio is playing but the tap is silent; leaving it unmuted")
                // A refusal only when TCC cannot be asked. When it can and said
                // yes, silence is not blamed on the permission: see `TapAccess`.
                self.tapAccess = TapAccess.resolve(tcc: self.lastTCCAnswer, proof: .notCapturing)
                let isRefusal = self.tapAccess == .denied
                self.status = .failed(
                    summary: String(
                        localized: "Not Receiving Audio",
                        comment: "Menu bar extra row: sound is playing but none reaches CoreEQ"),
                    message: isRefusal
                        ? String(
                            localized:
                                "CoreEQ isn’t receiving any audio, so it’s leaving your sound alone instead of replacing it. This is what a refused permission looks like.",
                            comment: "Engine failure, when the permission seems to be refused")
                        : String(
                            localized:
                                "CoreEQ isn’t receiving any audio, so it’s leaving your sound alone instead of replacing it.",
                            comment: "Engine failure: sound is playing but none reaches CoreEQ"))
            }
            // Kept watching either way. A verdict here is a reading of the
            // moment, not a sentence: allow the permission and the next sound
            // proves the tap, which promotes it and clears this.
            self.startProvingCapture(silentWhilePlaying: silent)
        }
        capturePoll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.capturePollInterval, execute: work)
    }

    // MARK: - Idling

    /// Revisits the idle decision on a timer, forever.
    ///
    /// One timer covers both directions. While running it is asking whether the
    /// device can be let go; while idle it is asking whether anything wants to
    /// play. Two timers would be two things to keep in step, and the state they
    /// disagreed about would be whether the Mac has any audio at all.
    private func scheduleIdleCheck() {
        idlePoll?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.evaluateIdleState()
            self.scheduleIdleCheck()
        }
        idlePoll = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idlePollInterval, execute: work)
    }

    /// Acts on `IdlePolicy`, and does nothing else.
    ///
    /// Every condition lives in the policy so that it can be tested without an
    /// audio device; this is only the hands. Anything resembling a decision that
    /// appears here belongs there instead.
    private func evaluateIdleState() {
        // Never while the tap is still being proved, and never while a restart
        // is already in flight: both are mid-transition, and a teardown from
        // underneath either leaves state describing a path that no longer
        // exists.
        guard !isMidTransition else { return }

        // Two different questions, because "is anyone playing" has two different
        // right answers depending on whether CoreEQ is one of them. Idle, the
        // device is not ours and its own running flag is both cheaper and
        // faster. Running, it would always be true — we are the one using it —
        // so the processes have to be asked instead, excluding ourselves.
        //
        // And running, the question is only asked when it can change the answer.
        // Sweeping every audio process costs about 6 ms; below the silence
        // threshold the verdict is `keepRunning` whatever it returns, so paying
        // that every couple of seconds for the whole life of the app would be
        // battery spent to confirm something already known.
        let silentSeconds = IdlePolicy.silence(
            observed: processor.observed.silentSeconds,
            hasReceivedAudio: processor.observed.hasReceivedAudio,
            secondsRunning: ioStartedAt.map { -$0.timeIntervalSinceNow } ?? 0)
        let isAnythingPlaying: Bool
        if isIdle {
            isAnythingPlaying = AudioDevices.isRunningSomewhere(outputDeviceID)
            // Asked again here rather than trusting the listener: the device
            // starting and hog mode being taken can arrive in either order.
            if isAnythingPlaying { updateExclusiveHold() }
        } else if silentSeconds >= IdlePolicy.idleAfter {
            isAnythingPlaying = AudioDevices.isAnyProcessPlayingOutput(
                excluding: tapExcludedProcess)
        } else {
            isAnythingPlaying = false
        }

        let stepsAside = settings.pausesWhileRecording && isRecordingSystemAudio
        let verdict = IdlePolicy.evaluate(
            isRunning: !isIdle && ioProcID != nil,
            silentSeconds: silentSeconds,
            isAnythingPlaying: isAnythingPlaying,
            isEnabled: isEnabled,
            isCaptureProven: captureProven,
            pausesWhenSilent: settings.pausesWhenSilent,
            isRecovering: status.summary != nil,
            stepsAsideForRecording: stepsAside,
            isOutputHeld: exclusiveHold?.deviceID == outputDeviceID)

        switch verdict {
        case .keepRunning, .stayIdle:
            break
        case .goIdle:
            goIdle(
                reason: stepsAside ? "a recording is capturing system audio" : "nothing is playing")
        case .resume:
            resumeFromIdle()
        }

        let paused = isIdle && stepsAside && isEnabled
        if paused != isPausedForRecording { isPausedForRecording = paused }

        checkForRecordingIfNeeded()
    }

    /// Looks for a recording in the background, and re-evaluates when the answer
    /// changes.
    ///
    /// Only while it can matter: while CoreEQ is rendering, when a recording
    /// would hear it twice, and while it has stepped aside, to see the recording
    /// end. An idle CoreEQ is rendering nothing, and the sweep would be
    /// battery spent on a question with no consequence. A resume re-evaluates
    /// straight away, so a recording already running when playback starts is
    /// found within one sweep rather than one poll interval.
    ///
    /// Polled because it has to be: Core Audio sends no notification when a
    /// process starts capturing — measured, a listener on every process's
    /// running-input flag never fired.
    private func checkForRecordingIfNeeded() {
        guard settings.pausesWhileRecording, isEnabled, captureProven,
            !isIdle || isPausedForRecording, !isCheckingForRecording
        else {
            if !settings.pausesWhileRecording || !isEnabled { isRecordingSystemAudio = false }
            return
        }
        isCheckingForRecording = true
        recordingCheckQueue.async { [weak self] in
            let recording = RecordingDetection.isRecordingSystemAudio(
                AudioDevices.recordingSnapshot())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isCheckingForRecording = false
                    guard recording != self.isRecordingSystemAudio else { return }
                    self.isRecordingSystemAudio = recording
                    self.logger.notice(
                        "\(recording ? "A recording is capturing system audio" : "The recording stopped", privacy: .public)"
                    )
                    self.evaluateIdleState()
                }
            }
        }
    }

    /// Whether the engine is between states, and must not be touched.
    ///
    /// A rebuild already scheduled, or a tap still being proved. Tearing down
    /// from under either leaves state describing a path that no longer exists —
    /// and in the proving case it would destroy the very path that has to run
    /// for the permission answer to arrive.
    private var isMidTransition: Bool {
        pendingRestart != nil || (capturePoll != nil && !captureProven)
    }

    /// Releases the sleep assertion by stopping the IO proc, and nothing else.
    ///
    /// The tap and the aggregate stay alive on purpose. The first version of
    /// this tore the whole path down and rebuilt it on resume, which broke
    /// playback outright over Bluetooth: rebuilding means creating a new
    /// aggregate around the output device at the exact moment a player is
    /// opening that device, so the device is reconfigured — and on Bluetooth
    /// renegotiated — underneath the client that just grabbed it. Players failed
    /// to start and only succeeded after several attempts, because each attempt
    /// was a race against us.
    ///
    /// Stopping is enough. `AudioDeviceStop` alone releases the assertion, and
    /// a tap left alive does *not* silence other processes while nothing is
    /// consuming it — both measured, the second because assuming it would was
    /// what made the destructive version look necessary. So while idle, audio
    /// plays normally and unprocessed, and resuming touches no topology at all.
    private func goIdle(reason: String) {
        guard !isIdle, let ioProcID, aggregateID != kAudioObjectUnknown else { return }
        AudioDeviceStop(aggregateID, ioProcID)
        // Stopped, the tap delivers nothing and mutes nothing, so there is no
        // evidence to wait for. `resumeFromIdle` picks the watch up again.
        capturePoll?.cancel()
        capturePoll = nil
        noteIdleStarted(reason: "stopped the IO proc, \(reason)")
    }

    /// `status` is deliberately untouched. Nothing has changed for the user:
    /// CoreEQ is on, and the next sound will be equalized.
    private func noteIdleStarted(reason: String) {
        isIdle = true
        idleCount += 1
        idleSince = Date()
        ioStartedAt = nil
        logger.info("Idle: \(reason, privacy: .public)")
    }

    private func noteIdleEnded() {
        if let idleSince { totalIdle += -idleSince.timeIntervalSinceNow }
        idleSince = nil
    }

    /// Starts the IO proc again because something wants to play.
    ///
    /// One call, against a device that was never taken apart. Nothing is
    /// created, nothing is renegotiated, and the player that triggered this
    /// keeps the device it just opened.
    private func resumeFromIdle() {
        guard isIdle else { return }
        guard let ioProcID, aggregateID != kAudioObjectUnknown else {
            // The path went away underneath us — a device change, or a failed
            // start. Rebuilding is the only option left, and it is safe here
            // because there is nothing to disturb.
            isIdle = false
            start()
            return
        }
        noteIdleEnded()
        isIdle = false
        // The delay lines describe audio from before the pause.
        processor.prepareForResume()
        let status = AudioDeviceStart(aggregateID, ioProcID)
        if status != noErr {
            logger.error("Resume failed (\(status)); rebuilding")
            start()
            return
        }
        ioStartedAt = Date()
        // A tap that went idle before delivering anything has still to show that
        // it can, muted or not.
        if !processor.observed.hasReceivedAudio { startProvingCapture() }
        logger.info("Resuming: audio is playing")
    }

    /// Our own audio process object, so our playback is not counted as evidence
    /// that audio is reaching everything *except* us.
    private var tapExcludedProcess: AudioObjectID {
        (try? processObjectID(for: getpid())) ?? AudioObjectID(kAudioObjectUnknown)
    }

    /// The apps the current tap leaves out, for the same reason:
    /// their sound is not evidence of anything about the tap.
    ///
    /// Only the capture proof ignores them, not the idle decision. Idle, an
    /// excluded app playing keeps the device running, which reads as "resume";
    /// running, it would read as "nothing playing" and go idle again — a loop
    /// of releasing and taking the device. Kept counted there, the engine stays
    /// running on silence while only an excluded app plays, which costs nothing
    /// audible.
    private var tapExcludedApps: Set<String> = []

    // MARK: - Change handling

    /// Watches the output device for anyone else starting to use it.
    ///
    /// On the device rather than the aggregate: the aggregate's running state is
    /// CoreEQ's own, and would say nothing about who else wants to play.
    private func installDeviceRunningListener(on deviceID: AudioObjectID) {
        removeDeviceRunningListener()
        var addr = propertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.evaluateIdleState() }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, block) == noErr {
            deviceRunningListener = block
            outputDeviceID = deviceID
        } else {
            logger.error("Failed to observe whether \(deviceID) is in use")
        }
    }

    private func removeDeviceRunningListener() {
        if let deviceRunningListener, outputDeviceID != kAudioObjectUnknown {
            var addr = propertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(
                outputDeviceID, &addr, .main, deviceRunningListener)
        }
        deviceRunningListener = nil
        outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Removes the observers that survive a restart. `start()` reinstalls them,
    /// so stopping and starting again is a complete cycle.
    private func removeSystemObservers() {
        removeDeviceRunningListener()
        exclusiveAccessMonitor.stop()
        exclusiveHold = nil
        if let defaultDeviceListener {
            var addr = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, .main, defaultDeviceListener
            )
        }
        defaultDeviceListener = nil

        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil

        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        activationObserver = nil

    }

    /// Asks every output device who owns it, and acts if the answer has changed.
    private func updateExclusiveHold() {
        let hold = ExclusiveAccess.currentHold(
            in: exclusiveAccessMonitor.readings(), me: getpid(),
            output: outputDeviceID == kAudioObjectUnknown ? nil : outputDeviceID,
            previous: exclusiveHold, appName: ExclusiveAccessMonitor.appName(of:))
        guard hold != exclusiveHold else { return }
        exclusiveHold = hold
        if let hold {
            logger.info(
                "Exclusive access to \(hold.deviceName, privacy: .public) by \(hold.appName ?? "another process", privacy: .public), was the output: \(hold.wasOutput, privacy: .public)"
            )
        } else {
            logger.info("Exclusive access ended")
            // Normally the default output moving back has already asked for this,
            // and a second request replaces the first.
            if case .heldExclusively = status {
                scheduleRestart(after: 0.5, reason: "exclusive access ended")
            }
        }
    }

    private func scheduleRestart(after delay: TimeInterval, reason: String) {
        logger.info("Restart scheduled: \(reason, privacy: .public)")
        restartCount += 1
        lastRestartReason = reason
        lastRestartAt = Date()
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRestart = nil
            self?.start()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Rebuilds when the device changes the shape of its output.
    ///
    /// The channel map is worked out once, at start, from the stream
    /// configuration as it was then. A device that renegotiates afterwards
    /// leaves the map describing a layout that no longer exists, and the audio
    /// goes to the wrong channels or nowhere. That is a candidate explanation
    /// for the report of an interface that plays "for a split second and then
    /// it's gone" — audio starts correct and the device then changes under it.
    ///
    /// A rebuild rather than a recomputed map: a device changing its channel
    /// count invalidates the aggregate built around it, not just the map.
    private func installStreamConfigurationListener() {
        var addr = propertyAddress(
            kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        let deviceID = aggregateID
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.aggregateID == deviceID else { return }
                self.scheduleRestart(after: 0.3, reason: "output stream configuration changed")
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, block)
        if status == noErr {
            streamConfigListener = block
        } else {
            logger.error("Failed to install stream configuration listener: \(status)")
        }
    }

    private func installDefaultDeviceListenerIfNeeded() {
        guard defaultDeviceListener == nil else { return }
        var addr = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // A different device is a fresh situation: whatever the previous
                // one exhausted in retries says nothing about this one.
                self.retryCount = 0
                self.scheduleRestart(after: 0.5, reason: "default output device changed")
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        if status == noErr {
            defaultDeviceListener = block
        } else {
            logger.error("Failed to install default device listener: \(status)")
        }
    }

    private func installSampleRateListener() {
        var addr = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        let deviceID = aggregateID
        let block: AudioObjectPropertyListenerBlock = { [weak self, processor] _, _ in
            // Marked here rather than after the hop, so the trace shows what the
            // hop itself costs.
            processor.rateTrace.mark(.listenerFired)
            Task { @MainActor in
                guard let self, self.aggregateID == deviceID else { return }
                if let rate = try? self.nominalSampleRate(of: deviceID) {
                    self.processor.setSampleRate(rate)
                    self.processor.rateTrace.mark(.rateStaged, rate: rate)
                    self.sampleRate = rate
                    self.scheduleRateTraceDump()
                    self.noteRateChange()
                }
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, block)
        if status == noErr {
            sampleRateListener = block
        } else {
            logger.error("Failed to install sample rate listener: \(status)")
        }
    }

    /// Watches the output device's own rate, which another application can
    /// change underneath the engine — a DAW opening a session, or a player
    /// that switches the device to each track's rate (#27).
    ///
    /// Alongside the aggregate's listener rather than instead of it: on the
    /// built-in speakers the aggregate followed the device and reported the new
    /// rate, but a device that brings its inputs into the aggregate may not, and
    /// this is the one that cannot miss.
    private func installDeviceRateListener(on deviceID: AudioObjectID) {
        var addr = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.deviceRateListenedID == deviceID else { return }
                self.noteRateChange()
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, block) == noErr {
            deviceRateListener = block
            deviceRateListenedID = deviceID
        } else {
            logger.error("Failed to observe the sample rate of \(deviceID)")
        }
    }

    /// How often the device is asked for its rate while a switch is in flight.
    ///
    /// Fifty milliseconds: fine enough to catch the rate settling promptly without
    /// hammering Core Audio.
    private static let ratePollInterval: TimeInterval = 0.05

    /// Consecutive matching reads required before rebuilding at the new rate.
    ///
    /// Three reads at 50 ms mean the device has reported the same new rate for at
    /// least 100 ms with no intervening rate notifications — short enough to keep
    /// switching snappy, while leaving margin against rebuilding mid-renegotiation.
    private static let rateStableReadCount = 3

    /// The longest a switch may take to hold one rate before the wait is abandoned.
    ///
    /// Sampled every 5 ms across seven switches, the device reported the new rate
    /// 352–373 ms after the write, so a second is nearly three times the slowest one
    /// measured — and a device still not there is refusing rather than slow. The old
    /// chain waited a fixed second *plus* a quarter for confirmation; this is the
    /// whole budget now, and it ends as soon as the new rate holds steady.
    private static let rateSettleTimeout: TimeInterval = 1.0

    /// The new rate most recently seen while waiting for a switch to hold.
    private var rateWhileSettling: Double?

    /// How many consecutive polls have reported `rateWhileSettling`.
    private var rateStableReads = 0

    /// When the current wait began, so repeated notifications cannot extend it forever.
    private var rateSettleStartedAt: Date?

    /// Cancels any in-flight rate-settle poll and clears its state.
    private func clearRateSettle() {
        rateSettle?.cancel()
        rateSettle = nil
        rateWhileSettling = nil
        rateStableReads = 0
        rateSettleStartedAt = nil
    }

    /// Waits for the device to hold a new rate, then rebuilds the path at it.
    ///
    /// The old shape of this was a one-second quiet period followed by two reads a
    /// quarter of a second apart. Both numbers were estimates of how long a switch
    /// takes; this version asks the device instead. It watches until
    /// `rateStableReadCount` consecutive reads agree on a rate different from
    /// `pathSampleRate` — resetting the count on any new notification — and rebuilds
    /// at that rate.
    ///
    /// Waiting for consecutive matching reads preserves the protection against the
    /// failure the old comment records: rebuilding in the middle of a renegotiation,
    /// which left coreaudiod unresponsive for minutes. Reads that still match
    /// `pathSampleRate` keep polling until the timeout, since a notification can
    /// arrive before the device begins reporting the new nominal rate.
    private func noteRateChange() {
        rateSettle?.cancel()
        guard deviceRateListenedID != kAudioObjectUnknown else {
            clearRateSettle()
            return
        }

        if rateSettleStartedAt == nil {
            rateSettleStartedAt = Date()
        }
        rateWhileSettling = nil
        rateStableReads = 0
        scheduleRateCheck(after: Self.ratePollInterval)
    }

    /// Schedules one look at the device's rate.
    private func scheduleRateCheck(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.checkDeviceRate() }
        }
        rateSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// One look: unchanged, still moving, holding, or confirmed.
    private func checkDeviceRate() {
        let deviceID = deviceRateListenedID
        guard pendingRestart == nil, deviceID != kAudioObjectUnknown, pathSampleRate > 0,
            let startedAt = rateSettleStartedAt
        else {
            clearRateSettle()
            return
        }

        guard Date().timeIntervalSince(startedAt) < Self.rateSettleTimeout else {
            let sawNewRate = rateWhileSettling != nil
            clearRateSettle()
            if sawNewRate {
                logger.error("The device never held one rate; leaving the path alone")
            }
            return
        }

        guard let current = try? nominalSampleRate(of: deviceID), current > 0 else {
            scheduleRateCheck(after: Self.ratePollInterval)
            return
        }

        // A notification can arrive before the device starts reporting the new rate,
        // so seeing the old rate again is not confirmation to stop waiting.
        guard abs(current - pathSampleRate) >= 1 else {
            rateWhileSettling = nil
            rateStableReads = 0
            scheduleRateCheck(after: Self.ratePollInterval)
            return
        }

        if let previous = rateWhileSettling, abs(current - previous) < 1 {
            rateStableReads += 1
        } else {
            rateWhileSettling = current
            rateStableReads = 1
        }

        guard rateStableReads >= Self.rateStableReadCount else {
            scheduleRateCheck(after: Self.ratePollInterval)
            return
        }

        clearRateSettle()
        scheduleRestart(
            after: 0,
            reason: "sample rate changed from \(Int(pathSampleRate)) to \(Int(current)) Hz")
    }

    /// Logs the trace once the cycles after a rate change have been recorded.
    ///
    /// A second, because the far edge of the window is what is being measured
    /// and it has not happened yet when the listener fires. Cheap to be
    /// generous: the ring holds about five seconds.
    private func scheduleRateTraceDump() {
        rateTraceDump?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let trace = self.processor.rateTrace.snapshot()
            let readings = RateWindow.readings(
                trace.cycles, ticksPerSecond: RateTrace.ticksPerSecond)
            self.logger.notice("\(RateWindow.summary(readings), privacy: .public)")

            // The full table only when there is something to explain. It runs to
            // hundreds of rows — too long for os_log, which truncates a message
            // well short of that — and on every measurement so far there has
            // been nothing in it worth keeping.
            guard RateWindow.widest(readings) != nil else { return }
            let report = RateWindow.report(cycles: trace.cycles, events: trace.events)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("coreeq-rate-trace.txt")
            try? report.write(to: url, atomically: true, encoding: .utf8)
            self.logger.notice("Rate trace written to \(url.path, privacy: .public)")
        }
        rateTraceDump = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Tries again when the app comes back to the front, but only after a
    /// refusal.
    ///
    /// Someone sent to System Settings to allow capture returns to an app that
    /// gave up ten seconds after starting and has no way to learn the answer
    /// changed — audio capture has no permission API to consult. Coming back is
    /// the signal, and starting is the only way to find out.
    ///
    /// Guarded on the refusal so this is not a restart on every activation: a
    /// working engine is left alone.
    ///
    /// Only for when TCC cannot be asked. When it can, a running CoreEQ learns
    /// nothing by trying again: measured on macOS 27, the permission is settled
    /// once per process, in both directions. Switched on in System Settings, the
    /// running app goes on reading a refusal and macOS offers to quit and reopen
    /// it; switched off, the running tap goes on capturing until relaunch. A
    /// once-a-second poll of the preflight was tried and never saw a change.
    private func installActivationObserverIfNeeded() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.retryAfterRefusal() }
        }
    }

    private func retryAfterRefusal() {
        // With TCC to ask there is nothing to gain. macOS settles the
        // permission once per process, so a change made in System Settings is
        // not visible here until CoreEQ is relaunched; the prompt says so.
        guard !AudioCapturePermission.isAvailable else { return }
        guard tapAccess == .denied else { return }
        logger.info("Returned to the foreground after a refusal; trying to capture again")
        start()
    }

    // MARK: - Permission

    /// Shows the macOS prompt, from a button CoreEQ has explained. Starts the
    /// engine when the answer is yes.
    ///
    /// Without TCC to ask, starting is the only way to ask: creating the tap
    /// raises the same prompt as a side effect, which is how it worked before.
    func requestPermission() {
        guard AudioCapturePermission.isAvailable else {
            start()
            return
        }
        AudioCapturePermission.request { [weak self] granted in
            guard let self else { return }
            self.logger.notice("Permission request answered: \(granted, privacy: .public)")
            self.checkPermission()
        }
    }

    /// Holds the engine down until the permission is given.
    ///
    /// Torn down rather than left as it was, so that whatever path an earlier
    /// attempt built — possibly a muted tap — cannot outlive the answer. A
    /// permission switched off while running does not arrive here: macOS keeps
    /// the running process's answer until it is relaunched.
    private func awaitPermission() {
        teardownEngine()
        idlePoll?.cancel()
        idlePoll = nil
        diagnostics = nil
        startedAt = nil
        isIdle = false
        isPausedForRecording = false
        status = .awaitingPermission
        logger.notice(
            "Waiting for the audio permission: \(String(describing: self.tapAccess), privacy: .public)"
        )
    }

    /// One reading of TCC, acted on only when it changed. `start()` does the
    /// rest: it builds on a yes and holds back on anything else.
    private func checkPermission() {
        guard let tcc = AudioCapturePermission.preflight(), tcc != lastTCCAnswer else { return }
        logger.notice("Audio permission is now \(String(describing: tcc), privacy: .public)")
        start()
    }

    private func installWakeObserverIfNeeded() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleRestart(after: 1.0, reason: "system woke from sleep")
            }
        }
    }

    // MARK: - Core Audio property helpers

    /// A default output device the engine cannot render through.
    ///
    /// Separate from `CoreAudioError` because nothing here is a failed Core
    /// Audio call. Every call succeeds; these are the cases where what comes
    /// back reports success and is nonetheless unusable.
    private enum UnusableOutputDevice: Error, LocalizedError {
        case aggregateDevice(name: String)
        case noOutputStreams(name: String)

        /// Whether trying again could produce a different answer. Nesting never
        /// will, so retrying only republishes the same failure three more times
        /// and leaves the user watching a status message flap. An empty
        /// aggregate from some cause we have not identified might be transient,
        /// so that one keeps the retries.
        var isPermanent: Bool {
            switch self {
            case .aggregateDevice: return true
            case .noOutputStreams: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .aggregateDevice(let name):
                return String(
                    localized:
                        "“\(name)” is an aggregate or multi-output device, which CoreEQ can’t equalize. Choose a single output device.",
                    comment: "Engine failure: the output device is made of several devices")
            case .noOutputStreams(let name):
                return String(
                    localized:
                        "The audio device CoreEQ built around “\(name)” reported no output channels, so there’s nowhere to send the equalized sound.",
                    comment: "Engine failure: the output device has no channels")
            }
        }
    }

    /// CoreEQ's own audio process could not be identified, so no tap could
    /// leave it out. See `SelfExclusion`. Not permanent: the lookup answers
    /// once Core Audio knows the process, so the ordinary retries apply.
    private struct SelfExclusionUnavailable: Error, LocalizedError {
        var errorDescription: String? {
            String(
                localized:
                    "CoreEQ couldn’t identify its own audio output, so it can’t leave itself out of what it captures. It’s leaving your sound alone and will try again.",
                comment: "Engine failure: CoreEQ couldn’t find its own audio process")
        }
    }

    private struct CoreAudioError: Error, LocalizedError {
        let status: OSStatus
        let operation: String

        /// The operation is for the log, through `String(describing:)`; the
        /// person gets what failed and the code to quote.
        var errorDescription: String? {
            String(
                localized: "CoreEQ couldn’t set up the audio path (error \(status)).",
                comment: "Engine failure: a Core Audio call failed; the number is its error code")
        }
    }

    /// A few words naming what went wrong, for the menu.
    private static func summary(for error: any Error) -> String {
        switch error {
        case is UnusableOutputDevice:
            return String(
                localized: "Unsupported Output Device",
                comment: "Menu bar extra row: CoreEQ can’t equalize this device")
        case is TapUnavailable:
            return String(
                localized: "System Audio Not Allowed",
                comment: "Menu bar extra row: CoreEQ couldn’t capture system audio")
        default:
            return String(
                localized: "Equalizer Unavailable",
                comment: "Menu bar extra row: CoreEQ couldn’t start equalizing")
        }
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw CoreAudioError(status: status, operation: operation) }
    }

    private func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// The live tap factory: the Core Audio calls, and nothing else.
    ///
    /// Everything deciding *which* taps a device needs, and what to do when only
    /// some of them can be made, lives in `TapAssembly` where a test can reach
    /// it. Those decisions are the part that has been wrong. This is the part
    /// that cannot be tested without the hardware.
    private final class LiveTapFactory: TapFactory {
        let outputUID: String
        let excluded: [AudioObjectID]
        /// The user's excluded apps, by bundle identifier. See `AppExclusion`.
        let excludedApps: [String]
        let muteBehavior: CATapMuteBehavior
        /// Set the moment any tap is created, which is the only ground truth
        /// about the permission there is.
        private(set) var didCreateATap = false

        init(
            outputUID: String, excluded: [AudioObjectID], excludedApps: [String],
            muteBehavior: CATapMuteBehavior
        ) {
            self.outputUID = outputUID
            self.excluded = excluded
            self.excludedApps = excludedApps
            self.muteBehavior = muteBehavior
        }

        func makeDeviceBoundTap(stream: Int) throws -> AssembledTap {
            try make(
                CATapDescription(
                    __excludingProcesses: excluded.map(NSNumber.init(value:)),
                    andDeviceUID: outputUID, withStream: stream),
                isDeviceBound: true, stream: stream)
        }

        func makeGlobalTap() throws -> AssembledTap {
            try make(
                CATapDescription(stereoGlobalTapButExcludeProcesses: excluded),
                isDeviceBound: false, stream: -1)
        }

        func destroy(_ tap: AssembledTap) {
            AudioHardwareDestroyProcessTap(tap.id)
        }

        private func make(
            _ description: CATapDescription, isDeviceBound: Bool, stream: Int
        ) throws -> AssembledTap {
            description.name = "CoreEQ System Tap"
            // Muting is earned, not assumed. `AudioHardwareCreateProcessTap`
            // returns success when the user has refused permission — the tap
            // reports a plausible format and delivers nothing — so a tap created
            // muted silences the Mac on the strength of a promise Core Audio has
            // not made. Unmuted, the same refusal costs only that the audio is
            // not equalized, which is how an equalizer should fail.
            description.muteBehavior = muteBehavior
            description.isPrivate = true
            AppExclusion.apply(excludedApps, to: description)

            var id = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateProcessTap(description, &id)
            guard status == noErr else { throw TapUnavailable(status: status) }
            didCreateATap = true

            let format = Self.format(of: id)
            // A tap the render path cannot read is worse than no tap: it would
            // mute every other process and play back reinterpreted bytes.
            guard format.isRenderable else {
                AudioHardwareDestroyProcessTap(id)
                throw UnrenderableTapFormat()
            }
            return AssembledTap(
                id: id, uuid: description.uuid, channels: format.channels,
                stream: stream, isDeviceBound: isDeviceBound)
        }

        private static func format(of tap: AudioObjectID) -> (channels: Int, isRenderable: Bool) {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &format) == noErr,
                format.mChannelsPerFrame > 0
            else {
                return (EQProcessor.OutputLayout().tapChannels, false)
            }
            let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            return (Int(format.mChannelsPerFrame), isFloat && format.mBitsPerChannel == 32)
        }
    }

    private func nominalSampleRate(of deviceID: AudioDeviceID) throws -> Double {
        var addr = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        try check(
            AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate),
            "reading the sample rate")
        return rate
    }

    private func processObjectID(for pid: pid_t) throws -> AudioObjectID {
        var addr = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pidValue = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &addr,
                UInt32(MemoryLayout<pid_t>.size), &pidValue, &size, &objectID
            ),
            "translating our PID to an audio process object"
        )
        return objectID
    }
}
