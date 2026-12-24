import Foundation

// Pause: time the owner marks Private as it happens (docs/keeper-ai-design.md §4.3). The Pendant has no way to stop
// recording, so a pause changes nothing about the audio. It is a third kind of Private mark, beside days and recordings.

/// What the iPhone's clocks say at one moment: the date it shows, which the owner or a time server can move, and the
/// seconds since it started, which count while it sleeps and only go back when it restarts.
public struct PauseReading: Sendable, Equatable {
    public var date: Date
    public var uptime: TimeInterval

    public init(date: Date, uptime: TimeInterval) {
        self.date = date
        self.uptime = uptime
    }

    public static func now() -> PauseReading { PauseReading(date: Date(), uptime: secondsSinceStart()) }

    private static func secondsSinceStart() -> TimeInterval {
        #if canImport(Darwin)
        var scale = mach_timebase_info_data_t()
        guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom != 0 else { return 0 }
        return Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1_000_000_000
        #else
        var value = timespec()
        guard clock_gettime(CLOCK_BOOTTIME, &value) == 0 else { return 0 }
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000
        #endif
    }
}

/// One pause: from the tap on Pause to the tap on Resume, as absolute times by the iPhone's clock, in whole seconds
/// rounded outward. No time zone is stored or read. A pause with no `end` is still running.
public struct PrivateStretch: Codable, Hashable, Sendable {
    /// Kept Private on each side of a pause, because the taps are timed by the iPhone and the audio by the Pendant.
    /// Keeper sets the Pendant's clock when it connects to sync, within about two seconds, and a page holds about a
    /// second and a half of sound. Between syncs the Pendant's clock runs on its own. Its drift hasn't been measured;
    /// two minutes allows for a poor crystal (100 parts per million, about 9 seconds a day) over 13 days without a sync.
    /// It can't allow for a clock that restarted after a flat battery, which may be wrong by any amount until a sync.
    public static let margin: TimeInterval = 120
    /// Disagreements between the date and the running time up to this are rounding and ordinary time corrections.
    static let clockTolerance: TimeInterval = 5

    public private(set) var start: Date
    /// Nil while the pause is running.
    public private(set) var end: Date?
    /// Seconds since the iPhone started, at the tap on Pause. Kept only while the pause is running.
    private(set) var uptime: TimeInterval?

    /// A pause that starts now.
    public init(startingAt reading: PauseReading) {
        start = Self.down(reading.date)
        // Down, so a reading right after the tap is never below it and taken for a restart.
        uptime = max(0, reading.uptime.rounded(.down))
    }

    /// A finished pause.
    public init(start: Date, end: Date) {
        self.start = Self.down(start)
        self.end = max(Self.up(end), Self.down(start).addingTimeInterval(1))
    }

    private static func down(_ date: Date) -> Date { Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down)) }
    private static func up(_ date: Date) -> Date { Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.up)) }

    public var isRunning: Bool { end == nil }

    /// Everything the pause keeps Private, `margin` included. A running pause has no end, so audio synced later counts.
    public var covered: DateInterval {
        let from = start.addingTimeInterval(-Self.margin)
        return DateInterval(start: from, end: max(from, end?.addingTimeInterval(Self.margin) ?? .distantFuture))
    }

    /// Whether this pause keeps at least `other`'s time Private.
    func contains(_ other: PrivateStretch) -> Bool {
        guard start <= other.start else { return false }
        guard let end else { return true }
        return other.end.map { $0 <= end } ?? false
    }

    /// How long a running pause has certainly lasted, whatever happened to the date meanwhile. After a restart this is
    /// only the time since it, so it is never too long.
    private func elapsed(at reading: PauseReading) -> TimeInterval {
        guard let uptime else { return 0 }
        return max(0, reading.uptime >= uptime ? reading.uptime - uptime : reading.uptime)
    }

    /// How long the pause has lasted, for the screen.
    public func duration(at reading: PauseReading) -> TimeInterval {
        if let end { return end.timeIntervalSince(start) }
        return max(elapsed(at: reading), reading.date.timeIntervalSince(start))
    }

    /// A running pause as the clock shows it now. If the iPhone's clock was moved back, the pause began earlier by the
    /// new clock than the time stored, so it starts there: audio timed by either clock stays Private.
    public func widened(at reading: PauseReading) -> PrivateStretch {
        guard isRunning else { return self }
        let began = reading.date.addingTimeInterval(-elapsed(at: reading))
        guard began < start.addingTimeInterval(-Self.clockTolerance) else { return self }
        var result = self
        result.start = Self.down(began)
        return result
    }

    /// The pause ended now. If the iPhone's clock was moved back meanwhile, even to before the start, it covers the pause
    /// by the old clock and by the new one, and all between: never less than was paused, and never an end before its start.
    public func ended(at reading: PauseReading) -> PrivateStretch {
        guard isRunning else { return self }
        let byOldClock = start.addingTimeInterval(elapsed(at: reading))
        let end = byOldClock > reading.date.addingTimeInterval(Self.clockTolerance) ? byOldClock : reading.date
        // Moved back by less than the tolerance, the end can still fall before the start; `init(start:end:)` puts it after.
        return PrivateStretch(start: widened(at: reading).start, end: end)
    }

    /// Whether ending the pause now covers more than the two taps, because the clock was moved back.
    public func clockMovedBack(at reading: PauseReading) -> Bool {
        guard isRunning else { return false }
        return widened(at: reading) != self
    }

    /// Whether the file may hold it: real times, in order, with the running time only on a running pause.
    var isValid: Bool {
        let real = Date.distantPast...Date.distantFuture
        guard real.contains(start) else { return false }
        guard let end else { return uptime.map { $0.isFinite && $0 >= 0 } ?? false }
        return real.contains(end) && start < end && uptime == nil
    }
}

/// Ignores the second tap of a double tap: Pause and Resume share a place on the screen, so it would undo the first.
public struct PauseTaps: Sendable {
    public static let gap: TimeInterval = 1
    private var last: TimeInterval?

    public init() {}

    public mutating func accept(at reading: PauseReading) -> Bool {
        if let last, reading.uptime >= last, reading.uptime - last < Self.gap { return false }
        last = reading.uptime
        return true
    }
}

/// One tap on Pause or Resume: what to write, once its holds are in place (`PrivateSwitches.pause`, `resume`).
public struct PauseChange: Sendable {
    public let number: Int
    public let subject: PrivateSwitches.Subject
    /// True for Pause, false for Resume.
    public let starts: Bool
    /// What the change writes: the running pause, or the finished one.
    public let stretch: PrivateStretch
    /// Set when the iPhone's clock was moved back during the pause, so more than the two taps stays Private.
    public let clockMovedBack: Bool

    public func write(to library: AssistantLibrary) throws {
        if starts { try library.startPause(stretch) } else { try library.endPause(as: stretch) }
    }
}

extension PrivateSwitches {
    /// The pause to show as running: the owner's last tap while its write is under way, then the file's, then one whose
    /// write failed and which is only held until Keeper closes (`problem(.pause)` says so).
    public func runningPause(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PrivateStretch? {
        if let asked = askedPause { return asked.on ? asked.stretch : nil }
        return marks.runningPause ?? pending.snapshot.runningPause
    }

    /// What went wrong with the last Pause or Resume, and that the pause isn't saved when the file has none.
    public func pauseProblem(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> String? {
        guard let running = runningPause(marks: marks, pending: pending), let message = problem(.pause(running)) else { return nil }
        let unsaved = askedPause == nil && marks.runningPause == nil && !message.contains(PauseWording.untilClosed)
        return unsaved ? message + " " + PauseWording.untilClosed : message
    }

    /// Finished pauses, newest first, without one being removed.
    public func finishedPauses(marks: PrivateMarkSet) -> [PrivateStretch] {
        marks.stretches.filter { !$0.isRunning && isOn(.finishedPause($0), marks: marks) }.sorted { $0.start > $1.start }
    }

    /// The owner tapped Pause. It is held from here on, before anything is written. Nil when a pause is already running.
    public mutating func pause(at reading: PauseReading, marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard runningPause(marks: marks, pending: pending) == nil else { return nil }
        return start(PrivateStretch(startingAt: reading), pending: pending)
    }

    /// Writes a pause again whose first write failed. It keeps its start.
    public mutating func pauseAgain(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard askedPause == nil, marks.runningPause == nil, let held = pending.snapshot.runningPause else { return nil }
        return start(held, pending: pending)
    }

    private mutating func start(_ stretch: PrivateStretch, pending: PendingPrivateMarks) -> PauseChange {
        let subject = Subject.pause(stretch)
        pending.hold(PrivateMarkSet(stretches: [stretch]), key: subject.key)
        return PauseChange(number: request(true, subject), subject: subject, starts: true, stretch: stretch, clockMovedBack: false)
    }

    /// The owner tapped Resume. The running pause is not let go until the finished one is saved (`finish`), so a failed
    /// write leaves it on. The finished one is held too, so a new pause tapped before that never leaves a gap.
    public mutating func resume(at reading: PauseReading, marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard let running = runningPause(marks: marks, pending: pending) else { return nil }
        let ended = running.ended(at: reading)
        pending.hold(PrivateMarkSet(stretches: [ended]), key: Subject.finishedPause(ended).key)
        let subject = Subject.pause(running)
        return PauseChange(number: request(false, subject), subject: subject, starts: false, stretch: ended,
                           clockMovedBack: running.clockMovedBack(at: reading))
    }

    /// A pause's write ended. Call after `written`, before the file is read again.
    public func finish(_ change: PauseChange, failure: String?, pending: PendingPrivateMarks) {
        guard !change.starts, failure == nil, isLatest(change.number, change.subject) else { return }
        pending.release(key: change.subject.key)
    }
}

/// What the pause screens say, kept here so tests can hold it to the truth: the Pendant never stops recording.
public enum PauseWording {
    public static let keepsRecording = "The Pendant keeps recording. Keeper still copies and keeps the audio."
    public static let before = "Marks time as Private until you resume. The Pendant keeps recording."
    public static let partly = "A recording only partly inside a pause is Private as a whole."
    public static let margin = "Keeper adds 2 minutes on each side of a pause, because the Pendant's clock and the iPhone's can differ."
    public static let flatBattery = "If the Pendant's battery ran flat, its clock can be wrong until the next sync, and a pause can miss what it recorded. Mark those recordings Private yourself."
    public static let turnOff = "To stop the recording itself, turn the Pendant off with its button."
    public static let removeWarning = "Keeper can use the words from this time again in Ask, recaps, to-dos and conversation cards, unless another Private mark covers them."
    public static let clockMoved = "Your iPhone's clock was moved back during this pause. Keeper keeps the time Private by both the old and the new clock, so the pause may look longer than it was. If the times look wrong, mark the day Private too."

    /// Under a day's or recording's Private switch while a pause covers some of it.
    public static func covering(isDay: Bool, times: String) -> String {
        (isDay ? "Some of this day is Private because of a pause: " : "Private because of a pause: ")
            + times + ". This switch doesn't change that. To remove a finished pause, open Today and tap Pauses."
    }

    /// How long a pause has lasted, down to minutes, and to hours from a day on.
    public static func length(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, min(seconds, 1e12)) / 60)
        if minutes < 1 { return "less than a minute" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours) hr" : "\(hours) hr \(minutes % 60) min" }
        let days = hours / 24
        let name = days == 1 ? "1 day" : "\(days) days"
        return hours % 24 == 0 ? name : "\(name) \(hours % 24) hr"
    }

    static let untilClosed = "This pause isn't saved, so it lasts only until Keeper closes."
    public static let unreadable = "You can't pause until this is fixed."

    static func failure(starting: Bool, reason: String) -> String {
        let because = reason.hasSuffix(".") ? reason : reason + "."
        return starting
            ? "Pause wasn't saved: \(because) \(untilClosed) Try again."
            : "The pause wasn't ended: \(because) It stays on. Try again."
    }

    static func removalFailure(reason: String) -> String {
        "The pause wasn't removed: \(reason.hasSuffix(".") ? reason : reason + ".") Try again."
    }
}
