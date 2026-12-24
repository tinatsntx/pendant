import Foundation

/// What the Private switches show (§4.3), kept out of the screens so it can be tested.
///
/// A switch shows what the owner asked for while that change's write is under way, then what the marks
/// file holds: for a day, its own mark (made from exactly that listing, `PrivateMarkSet.owns`); for a
/// recording, on when any of its audio, or a copy of it saved under another Bluetooth ID, overlaps a mark
/// (`PrivateMarkSet.covers(range:orCopiesIn:)`), since any marked audio keeps its transcript on the iPhone. A failed write never leaves
/// a switch claiming a protection the file does not hold: once a read made after the write has finished
/// arrives, the switch shows the file's state, and its message says the mark was not saved. The mark
/// itself stays held in `PendingPrivateMarks` for the rest of the process, which the message says.
/// Pause and Resume are one such switch, with rules of their own in PrivatePause.swift.
public struct PrivateSwitches: Sendable {
    /// One switch: a day as listed (its name, the exact interval its passages were grouped by, and the
    /// zone they were named in), a recording's exact audio, the running pause (one at a time), or a finished
    /// pause, which can only be removed.
    public enum Subject: Sendable, Equatable {
        case day(String, shown: DateInterval, timeZone: String)
        case recording(RecordingRange)
        case pause(PrivateStretch)
        case finishedPause(PrivateStretch)

        /// The switch's key, also used for its hold in `PendingPrivateMarks`.
        public var key: String {
            switch self {
            case let .day(day, shown, zone):
                "d:\(day)|\(zone)|\(shown.start.timeIntervalSinceReferenceDate)|\(shown.end.timeIntervalSinceReferenceDate)"
            case let .recording(range):
                "r:\(range.device):\(range.session):\(range.epoch)|\(range.start.page).\(range.start.packet)-\(range.end.page).\(range.end.packet)"
            case .pause:
                "p"
            case let .finishedPause(stretch):
                "f:\(stretch.start.timeIntervalSinceReferenceDate)|\(stretch.end?.timeIntervalSinceReferenceDate ?? 0)"
            }
        }
    }

    private struct Request: Sendable {
        var value: Bool
        var change: Int
        var subject: Subject
    }

    private struct Problem: Sendable {
        var message: String
        var subject: Subject
        /// For a recording, the audio the failed write was for that no later saved write has settled.
        var unsettled: [RecordingRange]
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
        requested[subject.key] = Request(value: value, change: changesMade, subject: subject)
        return changesMade
    }

    /// A change's write ended: `failure` is why it failed, or nil when it was saved. A failure is kept
    /// until a later saved write settles it, so another change never hides it: for a day, a saved write
    /// for the same listing; for a recording, saved writes for all of its audio. A saved write for part
    /// of a failed recording's audio (after Keeper split it) settles only that part, and the message
    /// stays on the rest.
    public mutating func written(_ change: Int, _ value: Bool, _ subject: Subject, failure: String?) {
        if let failure {
            var unsettled: [RecordingRange] = []
            if case let .recording(range) = subject { unsettled = [range] }
            let message = switch subject {
            case .day, .recording: Self.failureMessage(turningOn: value, reason: failure)
            case .pause: PauseWording.failure(starting: value, reason: failure)
            case .finishedPause: PauseWording.removalFailure(reason: failure)
            }
            problems[subject.key] = Problem(message: message, subject: subject, unsettled: unsettled)
        } else {
            problems[subject.key] = nil
            if case let .recording(saved) = subject {
                for (key, problem) in problems {
                    guard case .recording = problem.subject else { continue }
                    let rest = problem.unsettled.flatMap { $0.subtracting(saved) }
                    if rest.isEmpty {
                        problems[key] = nil
                    } else {
                        problems[key]?.unsettled = rest
                    }
                }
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

    /// The owner's last tap on Pause or Resume while no read has shown its write.
    var askedPause: (on: Bool, stretch: PrivateStretch)? {
        for request in requested.values {
            if case let .pause(stretch) = request.subject { return (request.value, stretch) }
        }
        return nil
    }

    /// Whether nothing was asked of this switch after a change.
    func isLatest(_ change: Int, _ subject: Subject) -> Bool {
        requested[subject.key].map { $0.change <= change } ?? true
    }

    /// Whether the switch shows on, given the marks file as last read.
    public func isOn(_ subject: Subject, marks: PrivateMarkSet, same: SameAudio = SameAudio()) -> Bool {
        if let asked = requested[subject.key]?.value { return asked }
        switch subject {
        case let .day(day, shown, zone): return marks.owns(day: day, shown: shown, timeZone: zone)
        case let .recording(range): return marks.covers(range: range, orCopiesIn: same)
        case .pause: return marks.runningPause != nil
        case let .finishedPause(stretch): return marks.stretches.contains(stretch)
        }
    }

    /// Why the switch's last write failed: for a day, the write for exactly that listing; for a
    /// recording, any failed write for its audio that no saved write has settled, including one made
    /// through another switch before Keeper regrouped the recordings.
    public func problem(_ subject: Subject) -> String? {
        switch subject {
        case .day, .pause, .finishedPause:
            return problems[subject.key]?.message
        case let .recording(range):
            return problems.values.first { $0.unsettled.contains { $0.overlaps(range) } }?.message
        }
    }

    public static func failureMessage(turningOn: Bool, reason: String) -> String {
        let because = reason.hasSuffix(".") ? reason : reason + "."
        return turningOn
            ? "Private wasn't saved: \(because) It's protected until Keeper closes. Try again."
            : "Private wasn't turned off: \(because) Try again."
    }

}
