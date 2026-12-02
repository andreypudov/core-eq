import Foundation

/// Decides which changes are one step for Undo.
///
/// A drag changes a value dozens of times a second, and so does scrolling over a
/// knob. Undo has to take back the gesture rather than its last half decibel, so
/// changes to the same control that follow each other closely are one step.
struct EditCoalescer {
    /// The control a continuous change came from. A change without one — adding
    /// a band, Revert — is always a step of its own.
    enum Control: Hashable {
        case band(Int)
        case filter(UUID)
        case tone(bass: Bool, mid: Bool, treble: Bool)
        case preamp
    }

    /// How long a control may rest before its next change is a new step.
    static let pause: TimeInterval = 1

    private var last: (control: Control, time: TimeInterval)?

    /// Whether a change to `control` at `time` starts a new step.
    mutating func startsNewStep(_ control: Control?, at time: TimeInterval) -> Bool {
        defer { last = control.map { ($0, time) } }
        guard let control, let last, last.control == control else { return true }
        return time - last.time > Self.pause
    }

    /// Makes the next change a step of its own, whatever it is.
    mutating func reset() { last = nil }
}
