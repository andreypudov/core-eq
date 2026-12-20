import Foundation
import Testing

/// When the audio path should rebuild after a sample-rate change notification.
///
/// Rebuilding while the device is still switching risks wedging `coreaudiod`
/// (#27); abandoning a slow switch leaves the audio chopped until restart. The
/// rules below pin down both boundaries.
struct RateSettlePolicyTests {

    /// One tick per microsecond so timestamps read cleanly in milliseconds.
    private static let ticksPerSecond: Double = 1_000_000

    private static func ms(_ value: Double) -> UInt64 {
        UInt64((value * 1_000).rounded())
    }

    /// Synthesises a contiguous run of IO cycles at `rate` starting at `startMs`.
    private static func cycles(
        startingAtMs startMs: Double, count: Int, rate: Double, frames: Int = 512,
        configuredRate: Double? = nil
    ) -> [RateCycle] {
        let cycleMs = Double(frames) / rate * 1_000
        return (0..<count).map { index in
            RateCycle(
                hostTime: ms(startMs + Double(index) * cycleMs),
                sampleTime: Double(index * frames) + Double(frames),
                frames: frames,
                configuredRate: configuredRate ?? rate)
        }
    }

    // MARK: - Playing audio (IO cadence path)

    /// Reproduces the measured MacBook Pro speaker timeline: nominal rate
    /// changes at 469 ms, notification arrives at 529 ms, and callbacks stay
    /// silent until 982 ms. The policy must wait until audio actually resumes.
    @Test func waitsThroughTheSwitchGapUntilIOResumesAtTheNewRate() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        let preSwitchCycles = Self.cycles(startingAtMs: 400, count: 6, rate: 48_000)

        policy.noteNotification(at: Self.ms(529))

        // Nominal rate already reports 44.1 kHz, but no callbacks have resumed.
        for pollMs in stride(from: 579.0, through: 979.0, by: 50.0) {
            #expect(
                policy.evaluate(
                    at: Self.ms(pollMs), nominalRate: 44_100, pathSampleRate: 48_000,
                    cycles: preSwitchCycles) == .wait,
                "rebuilt during the switch gap at \(pollMs) ms")
        }

        // Callbacks resume at 982 ms at 44.1 kHz (~11.6 ms per 512-frame cycle).
        let resumed =
            preSwitchCycles + Self.cycles(startingAtMs: 982, count: 4, rate: 44_100)
        #expect(
            policy.evaluate(
                at: Self.ms(1_029), nominalRate: 44_100, pathSampleRate: 48_000, cycles: resumed)
                == .rebuild(to: 44_100))
    }

    /// Tail cycles still arriving at the old rate (48 kHz vs 44.1 kHz, an 8.8%
    /// difference) must not satisfy the cadence check for the new rate.
    @Test func oldRateTailCyclesDoNotTriggerARebuild() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(500))

        let tailAtOldRate = Self.cycles(startingAtMs: 510, count: 8, rate: 48_000)
        #expect(
            policy.evaluate(
                at: Self.ms(700), nominalRate: 44_100, pathSampleRate: 48_000, cycles: tailAtOldRate
            ) == .wait)
    }

    /// Even if IO resumes immediately, the minimum post-notification delay
    /// holds back the rebuild briefly so paired notifications or a quick round
    /// trip can arrive first.
    @Test func respectsMinimumDelayAfterLastNotification() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(500))

        let resumed = Self.cycles(startingAtMs: 505, count: 5, rate: 44_100)
        #expect(
            policy.evaluate(
                at: Self.ms(580), nominalRate: 44_100, pathSampleRate: 48_000, cycles: resumed)
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(600), nominalRate: 44_100, pathSampleRate: 48_000, cycles: resumed)
                == .rebuild(to: 44_100))
    }

    /// A single gap followed by resumed cycles still confirms once enough
    /// contiguous cycles at the new rate have arrived.
    @Test func recoversAfterASilenceGapBetweenPostNotificationCycles() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(500))

        let oneTailCycle = [
            RateCycle(hostTime: Self.ms(505), sampleTime: 512, frames: 512, configuredRate: 48_000)
        ]
        let resumed =
            oneTailCycle + Self.cycles(startingAtMs: 950, count: 4, rate: 44_100)
        #expect(
            policy.evaluate(
                at: Self.ms(1_000), nominalRate: 44_100, pathSampleRate: 48_000, cycles: resumed)
                == .rebuild(to: 44_100))
    }

    // MARK: - Idle / silent (quiet-period fallback)

    /// With no IO cycles, the policy keeps the conservative one-second quiet
    /// period followed by two matching reads a quarter of a second apart.
    @Test func nothingPlayingFallsBackToQuietPeriodAndTwoReads() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(100))

        #expect(
            policy.evaluate(
                at: Self.ms(1_050), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .wait)
        // First read at 1.0 s after notification.
        #expect(
            policy.evaluate(
                at: Self.ms(1_100), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .wait)
        // Too soon for the second read (0.20 s < 0.25 s).
        #expect(
            policy.evaluate(
                at: Self.ms(1_300), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .wait)
        // Second matching read at +0.25 s triggers the rebuild.
        #expect(
            policy.evaluate(
                at: Self.ms(1_350), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .rebuild(to: 44_100))
    }

    // MARK: - Slow devices, repeated notifications, and round trips

    /// A slow device or a DAW stepping through several rates sends repeated
    /// notifications past the old 1 s cap. Each notification restarts the wait
    /// and the policy still rebuilds once the device settles.
    @Test func slowDeviceWithRepeatedNotificationsStillRebuilds() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)

        policy.noteNotification(at: Self.ms(0))
        #expect(
            policy.evaluate(
                at: Self.ms(600), nominalRate: 48_000, pathSampleRate: 44_100, cycles: []) == .wait)

        policy.noteNotification(at: Self.ms(700))
        #expect(
            policy.evaluate(
                at: Self.ms(1_300), nominalRate: 88_200, pathSampleRate: 44_100, cycles: [])
                == .wait)

        policy.noteNotification(at: Self.ms(1_400))
        #expect(
            policy.evaluate(
                at: Self.ms(2_350), nominalRate: 96_000, pathSampleRate: 44_100, cycles: [])
                == .wait)
        // Quiet period reached at 2400 ms (1.0 s after the last notification).
        #expect(
            policy.evaluate(
                at: Self.ms(2_400), nominalRate: 96_000, pathSampleRate: 44_100, cycles: [])
                == .wait)
        // Confirmed at 2650 ms (+0.25 s).
        #expect(
            policy.evaluate(
                at: Self.ms(2_650), nominalRate: 96_000, pathSampleRate: 44_100, cycles: [])
                == .rebuild(to: 96_000))
    }

    /// If the rate is still moving between the two quiet-period reads, the
    /// policy starts a fresh confirmation pair instead of giving up.
    @Test func rateMovingDuringQuietConfirmationKeepsWaitingAndRebuilds() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(0))

        // First read sees 48 kHz at 1.0 s; second read sees 96 kHz at 1.25 s.
        #expect(
            policy.evaluate(
                at: Self.ms(1_000), nominalRate: 48_000, pathSampleRate: 44_100, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_250), nominalRate: 96_000, pathSampleRate: 44_100, cycles: [])
                == .wait)
        // Next matching read 0.25 s later confirms 96 kHz.
        #expect(
            policy.evaluate(
                at: Self.ms(1_500), nominalRate: 96_000, pathSampleRate: 44_100, cycles: [])
                == .rebuild(to: 96_000))
    }

    /// A quick round trip (48 -> 44.1 -> 48 kHz) must settle quietly without
    /// rebuilding the path.
    @Test func quickRoundTripBackToOriginalRateDoesNotRebuild() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)

        policy.noteNotification(at: Self.ms(0))
        #expect(
            policy.evaluate(
                at: Self.ms(150), nominalRate: 44_100, pathSampleRate: 48_000, cycles: []) == .wait)

        // Switched back to 48 kHz at 300 ms before IO resumed at 44.1 kHz.
        policy.noteNotification(at: Self.ms(300))
        let resumedAtOriginal = Self.cycles(startingAtMs: 700, count: 6, rate: 48_000)
        #expect(
            policy.evaluate(
                at: Self.ms(800), nominalRate: 48_000, pathSampleRate: 48_000,
                cycles: resumedAtOriginal) == .wait)

        // Quiet period confirms the rate is back at 48 kHz -> settled, no rebuild.
        #expect(
            policy.evaluate(
                at: Self.ms(1_300), nominalRate: 48_000, pathSampleRate: 48_000,
                cycles: resumedAtOriginal) == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_550), nominalRate: 48_000, pathSampleRate: 48_000,
                cycles: resumedAtOriginal) == .settled)
    }

    /// A transient read failure (`nil`) keeps polling rather than abandoning
    /// the switch.
    @Test func transientReadFailureKeepsWaiting() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(0))

        #expect(
            policy.evaluate(at: Self.ms(500), nominalRate: nil, pathSampleRate: 48_000, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_000), nominalRate: nil, pathSampleRate: 48_000, cycles: []) == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_100), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_350), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .rebuild(to: 44_100))
    }

    /// A rate that cannot be read for a second stops the polling instead of
    /// retrying every 50 ms for as long as the engine runs.
    @Test func persistentReadFailureStopsWaiting() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(0))

        #expect(
            policy.evaluate(at: Self.ms(100), nominalRate: nil, pathSampleRate: 48_000, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_050), nominalRate: nil, pathSampleRate: 48_000, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_100), nominalRate: nil, pathSampleRate: 48_000, cycles: [])
                == .unreadable)
        // Stopped: nothing is pending until the next notification.
        #expect(
            policy.evaluate(
                at: Self.ms(1_150), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .settled)
    }

    /// The limit is for failures in a row: one good read starts the count
    /// again.
    @Test func successfulReadRestartsTheFailureCount() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(0))

        #expect(
            policy.evaluate(at: Self.ms(100), nominalRate: nil, pathSampleRate: 48_000, cycles: [])
                == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(900), nominalRate: 44_100, pathSampleRate: 48_000, cycles: [])
                == .wait)
        // 1.1 s after the first failure, but only 0.2 s into the second run.
        #expect(
            policy.evaluate(
                at: Self.ms(1_000), nominalRate: nil, pathSampleRate: 48_000, cycles: []) == .wait)
        #expect(
            policy.evaluate(
                at: Self.ms(1_200), nominalRate: nil, pathSampleRate: 48_000, cycles: []) == .wait)
    }

    /// A second notification after audio had already started resuming resets
    /// the cycle window so only cycles after the latest notification count.
    @Test func laterNotificationInvalidatesEarlierResumedCycles() {
        var policy = RateSettlePolicy(ticksPerSecond: Self.ticksPerSecond)
        policy.noteNotification(at: Self.ms(100))

        let firstSwitchCycles = Self.cycles(startingAtMs: 250, count: 5, rate: 44_100)
        // A second notification arrives at 400 ms (e.g. aggregate followed device).
        policy.noteNotification(at: Self.ms(400))

        // Cycles from 250..300 ms predate the 400 ms notification and must not count.
        #expect(
            policy.evaluate(
                at: Self.ms(550), nominalRate: 44_100, pathSampleRate: 48_000,
                cycles: firstSwitchCycles) == .wait)

        let postSecondCycles =
            firstSwitchCycles + Self.cycles(startingAtMs: 560, count: 4, rate: 44_100)
        #expect(
            policy.evaluate(
                at: Self.ms(610), nominalRate: 44_100, pathSampleRate: 48_000,
                cycles: postSecondCycles)
                == .rebuild(to: 44_100))
    }
}
