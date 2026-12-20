import Foundation

/// When to rebuild the audio path after a sample-rate change notification.
///
/// A sample-rate change is not one event: the output device stops audio for
/// half a second or more while it renegotiates, the nominal rate changes once
/// partway through that gap, and callbacks resume only after the hardware has
/// finished switching. Rebuilding as soon as the nominal rate changes lands in
/// the middle of the switch, which in #27 coincided with `coreaudiod` becoming
/// unresponsive for minutes.
///
/// While audio is playing, `RateTrace` already records every IO cycle, so the
/// engine does not have to guess how long the switch took: it waits until the
/// nominal rate differs from the path's rate, a short minimum time has passed
/// since the last notification, and post-notification IO cycles have resumed at
/// the new rate's cadence.
///
/// When nothing is playing — or if IO does not resume — there are no cycles to
/// confirm against, so the policy falls back to the conservative quiet period:
/// one second without another notification followed by two matching reads a
/// quarter of a second apart. It never gives up while the device is at a
/// different rate, because leaving the path un-rebuilt reproduces #27.
///
/// The one thing it does give up on is a device whose rate cannot be read at
/// all for `readFailureLimit`. There is nothing to rebuild towards, and a
/// device that has gone away is rebuilt for by the default-device listener.
///
/// The path's rate is the engine's, passed in on every poll rather than kept
/// here, so there is one copy of it.
struct RateSettlePolicy: Equatable {

    /// What the engine should do on this poll.
    enum Verdict: Equatable {
        /// The switch has not settled yet; poll again.
        case wait
        /// Settled at a new rate; rebuild the audio path.
        case rebuild(to: Double)
        /// Settled back at the path's rate; stop waiting without rebuilding.
        case settled
        /// The device's rate could not be read for `readFailureLimit`; stop
        /// waiting without rebuilding.
        case unreadable
    }

    /// How often the engine polls while a switch is in flight.
    static let pollInterval: TimeInterval = 0.05

    /// Shortest time after the last notification before resumed IO can trigger
    /// a rebuild, leaving room for paired device/aggregate notifications and
    /// quick round trips to arrive.
    static let minimumSettleDelay: TimeInterval = 0.1

    /// Quiet period without another notification before falling back to the
    /// two-read confirmation when IO has not resumed at the new rate.
    static let quietPeriod: TimeInterval = 1.0

    /// Gap between the two matching reads on the quiet-period fallback path.
    static let confirmationInterval: TimeInterval = 0.25

    /// How close a cycle's observed cadence must sit to `nominalRate` to count
    /// as IO running at the new rate.
    ///
    /// Five percent sits comfortably above normal IO scheduling jitter while
    /// still separating 44.1 and 48 kHz (an 8.1–8.8% step), so tail cycles
    /// from the old rate cannot satisfy the check.
    static let cadenceTolerance = 0.05

    /// Consecutive matching cadence readings required to confirm that IO has
    /// resumed at the new rate.
    static let requiredCadenceReadings = 3

    /// How long reads of the device's rate may keep failing before the policy
    /// stops polling. A read that fails once or twice is retried.
    static let readFailureLimit: TimeInterval = 1.0

    /// First read taken once the quiet period has elapsed, awaiting a second
    /// matching read `confirmationInterval` later.
    private struct QuietRead: Equatable {
        var hostTime: UInt64
        var rate: Double
    }

    /// Timebase conversion matching `RateCycle.hostTime`.
    let ticksPerSecond: Double

    /// Timestamp of the most recent rate-change notification.
    private(set) var lastNotificationHostTime: UInt64?

    private var firstQuietRead: QuietRead?

    /// When the current run of failed reads began, if the last read failed.
    private var firstFailedRead: UInt64?

    init(ticksPerSecond: Double = RateTrace.ticksPerSecond) {
        self.ticksPerSecond = ticksPerSecond
    }

    /// Records a rate-change notification, restarting the settle window.
    mutating func noteNotification(at hostTime: UInt64) {
        lastNotificationHostTime = hostTime
        firstQuietRead = nil
    }

    /// Clears any in-flight settle state.
    mutating func reset() {
        lastNotificationHostTime = nil
        firstQuietRead = nil
        firstFailedRead = nil
    }

    /// Decides whether to keep waiting, rebuild at a new rate, or stop waiting.
    ///
    /// - Parameters:
    ///   - hostTime: Current `mach_absolute_time` timestamp.
    ///   - nominalRate: The output device's current nominal rate, or `nil` if
    ///     reading it failed.
    ///   - pathSampleRate: The rate the current audio path was built at.
    ///   - cycles: Recent IO cycles from `RateTrace.snapshot()`, oldest first.
    /// - Returns: Whether to keep waiting, rebuild at a new rate, or stop
    ///   waiting.
    mutating func evaluate(
        at hostTime: UInt64, nominalRate: Double?, pathSampleRate: Double, cycles: [RateCycle]
    ) -> Verdict {
        guard pathSampleRate > 0, ticksPerSecond > 0,
            let notificationHostTime = lastNotificationHostTime
        else {
            return .settled
        }

        guard let nominalRate, nominalRate > 0 else {
            let failingSince = firstFailedRead ?? hostTime
            firstFailedRead = failingSince
            guard seconds(from: failingSince, to: hostTime) < Self.readFailureLimit else {
                reset()
                return .unreadable
            }
            return .wait
        }
        firstFailedRead = nil

        let sinceNotification = seconds(from: notificationHostTime, to: hostTime)
        let rateChanged = abs(nominalRate - pathSampleRate) >= 1

        // Fast path while audio is playing: rebuild as soon as the minimum
        // post-notification delay has elapsed and IO has resumed at the new
        // rate's cadence.
        if rateChanged,
            sinceNotification >= Self.minimumSettleDelay,
            Self.hasResumedIO(
                cycles: cycles, after: notificationHostTime, at: nominalRate,
                ticksPerSecond: ticksPerSecond)
        {
            reset()
            return .rebuild(to: nominalRate)
        }

        // Fallback path when nothing is playing (no IO cycles) or IO has not
        // resumed at the new rate: wait for a one-second quiet period followed
        // by two matching reads a quarter of a second apart.
        guard sinceNotification >= Self.quietPeriod else {
            firstQuietRead = nil
            return .wait
        }

        guard let first = firstQuietRead else {
            firstQuietRead = QuietRead(hostTime: hostTime, rate: nominalRate)
            return .wait
        }

        let sinceFirstRead = seconds(from: first.hostTime, to: hostTime)
        guard sinceFirstRead >= Self.confirmationInterval else {
            return .wait
        }

        // If the rate is still moving, start a fresh confirmation pair rather
        // than abandoning the switch and leaving the path at the wrong rate.
        guard abs(nominalRate - first.rate) < 1 else {
            firstQuietRead = QuietRead(hostTime: hostTime, rate: nominalRate)
            return .wait
        }

        reset()
        return rateChanged ? .rebuild(to: nominalRate) : .settled
    }

    /// Seconds between two host times, or zero if `end` is not after `start`.
    private func seconds(from start: UInt64, to end: UInt64) -> TimeInterval {
        end > start ? Double(end - start) / ticksPerSecond : 0
    }

    /// Whether post-notification IO cycles show a contiguous streak whose
    /// cadence matches `rate`.
    static func hasResumedIO(
        cycles: [RateCycle],
        after notificationHostTime: UInt64,
        at rate: Double,
        ticksPerSecond: Double = RateTrace.ticksPerSecond
    ) -> Bool {
        guard rate > 0, ticksPerSecond > 0 else { return false }
        let postNotification = cycles.filter { $0.hostTime > notificationHostTime }
        let readings = RateWindow.readings(postNotification, ticksPerSecond: ticksPerSecond)
        var streak = 0
        for reading in readings {
            if abs(reading.observedRate / rate - 1) <= cadenceTolerance {
                streak += 1
                if streak >= requiredCadenceReadings { return true }
            } else {
                streak = 0
            }
        }
        return false
    }
}
