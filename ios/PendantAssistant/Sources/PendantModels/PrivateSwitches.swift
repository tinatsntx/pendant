import Foundation

/// What the Private switches show (§4.3), kept out of the screens so it can be tested.
///
/// A switch shows what the owner asked for while that change's write is under way, then what the marks
/// file holds for exactly the day's listed hours or the recording's audio. A failed write never leaves
/// a switch claiming a protection the file does not hold: once a read made after the write has finished
/// arrives, the switch shows the file's state, and its message says the mark was not saved. The mark
/// itself stays held in `PendingPrivateMarks` for the rest of the process, which the message says.
public struct PrivateSwitches: Sendable {
    /// One switch: a day as listed (its name and the exact interval its passages were grouped by), or
    /// a recording's exact audio.
    public enum Subject: Sendable, Equatable {
        case day(String, shown: DateInterval)
        case recording(RecordingRange)

        /// The switch's key, also used for its hold in `PendingPrivateMarks`.
        public var key: String {
            switch self {
            case let .day(day, shown):
                "d:\(day)|\(shown.start.timeIntervalSinceReferenceDate)|\(shown.end.timeIntervalSinceReferenceDate)"
            case let .recording(range):
                "r:\(range.device):\(range.session):\(range.epoch)|\(range.start.page).\(range.start.packet)-\(range.end.page).\(range.end.packet)"
            }
        }
    }

    private struct Request: Sendable {
        var value: Bool
        var change: Int
    }

    private struct Problem: Sendable {
        var message: String
        var subject: Subject
    }

    private var requested: [String: Request] = [:]
    private var problems: [String: Problem] = [:]
    /// Numbers changes as they are made, and counts those whose write has finished.
    public private(set) var changesMade = 0
    public private(set) var changesWritten = 0

    public init() {}

    /// The owner turned a switch. Returns the change's number.
    public mutating func request(_ value: Bool, _ subject: Subject) -> Int {
        changesMade += 1
        requested[subject.key] = Request(value: value, change: changesMade)
        return changesMade
    }

    /// A change's write ended: `failure` is why it failed, or nil when it was saved. A failure is kept
    /// until a later write for the same hours or audio succeeds, so another change never hides it.
    public mutating func written(_ change: Int, _ value: Bool, _ subject: Subject, failure: String?) {
        if let failure {
            problems[subject.key] = Problem(message: Self.failureMessage(turningOn: value, reason: failure), subject: subject)
        } else {
            problems[subject.key] = nil
            if !value {
                // Turning off saved settles earlier failures for audio or hours it covers.
                problems = problems.filter { !Self.settles(subject, $0.value.subject) }
            }
        }
        changesWritten = max(changesWritten, change)
    }

    /// A read of the marks file arrived that started once `written` changes had finished. Requests
    /// made since are still shown; the rest now show the file.
    public mutating func loaded(written: Int) {
        requested = requested.filter { $0.value.change > written }
    }

    /// The switches whose latest write had not finished when a read started: such a read settles no
    /// hold for them (`PendingPrivateMarks.settle`).
    public var waiting: Set<String> { Set(requested.keys) }

    /// Whether the switch shows on, given the marks file as last read.
    public func isOn(_ subject: Subject, marks: PrivateMarkSet) -> Bool {
        if let asked = requested[subject.key]?.value { return asked }
        switch subject {
        case let .day(day, shown): return marks.covers(day: day, shown: shown)
        case let .recording(range): return marks.covers(range: range)
        }
    }

    /// Why the switch's last write failed: for a day, the write for exactly those hours; for a
    /// recording, any write for its audio, including one made through another switch before Keeper
    /// regrouped the recordings.
    public func problem(_ subject: Subject) -> String? {
        switch subject {
        case .day:
            return problems[subject.key]?.message
        case let .recording(range):
            return problems.values.first {
                if case let .recording(failed) = $0.subject { return failed.overlaps(range) }
                return false
            }?.message
        }
    }

    public static func failureMessage(turningOn: Bool, reason: String) -> String {
        let because = reason.hasSuffix(".") ? reason : reason + "."
        return turningOn
            ? "Private wasn't saved: \(because) It's protected until Keeper closes. Try again."
            : "Private wasn't turned off: \(because) Try again."
    }

    private static func settles(_ saved: Subject, _ failed: Subject) -> Bool {
        switch (saved, failed) {
        case let (.recording(off), .recording(failed)): off.overlaps(failed)
        case let (.day(name, shown), .day(failedName, failedShown)):
            name == failedName && failedShown.start >= shown.start && failedShown.end <= shown.end
        default: false
        }
    }
}
