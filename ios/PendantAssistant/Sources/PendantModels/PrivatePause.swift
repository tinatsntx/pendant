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
///
/// While a pause runs and the iPhone's clock no longer agrees with the tap, Keeper leaves the Pendant's clock alone
/// (`clockMoved`), so all audio of the pause is timed by the clock of the tap. The start never moves.
public struct PrivateStretch: Codable, Hashable, Sendable {
    /// Kept Private on each side of a pause, because the taps are timed by the iPhone and the audio by the Pendant. An
    /// estimate. Keeper sets the Pendant's clock when it connects to sync, within about two seconds, and a page holds about
    /// a second and a half of sound. A change of the iPhone's clock up to `clockTolerance` counts as none. The rest allows
    /// for a poor crystal in the Pendant (100 parts per million, about 9 seconds a day) over 9 days without a sync. Its
    /// drift hasn't been measured. It can't allow for a clock that restarted after a flat battery, which may be wrong by
    /// any amount until a sync.
    public static let margin: TimeInterval = 120
    /// The date and the running time may disagree by this much before the clock counts as changed: automatic time
    /// corrections, and the two drifting apart in a pause of weeks.
    static let clockTolerance: TimeInterval = 30

    public private(set) var start: Date
    /// Nil while the pause is running.
    public private(set) var end: Date?
    /// Seconds since the iPhone started, at the tap on Pause. Kept only while the pause is running.
    private(set) var uptime: TimeInterval?
    /// True once a pause ended with the iPhone's clock changed, only to explain its length. Otherwise absent.
    private(set) var changed: Bool?

    /// A pause that starts now.
    public init(startingAt reading: PauseReading) {
        start = Self.down(reading.date)
        // Down, so a reading right after the tap is never below it and taken for a restart.
        uptime = max(0, reading.uptime.rounded(.down))
    }

    /// A finished pause.
    public init(start: Date, end: Date, clockChanged: Bool = false) {
        self.start = Self.down(start)
        self.end = max(Self.up(end), Self.down(start).addingTimeInterval(1))
        changed = clockChanged ? true : nil
    }

    private static func down(_ date: Date) -> Date { Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down)) }
    private static func up(_ date: Date) -> Date { Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.up)) }

    public var isRunning: Bool { end == nil }

    /// Whether the iPhone's clock had changed when the pause ended, so it may look longer than it was.
    public var clockChanged: Bool { changed == true }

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

    /// Whether the iPhone's clock no longer agrees with the tap on Pause: the date and the running time have moved apart. A
    /// running time below the one at the tap means the iPhone restarted, and then nothing can be said. A restart first seen
    /// later than that looks like a changed clock, since iOS gives apps no boot identifier.
    public func clockMoved(at reading: PauseReading) -> Bool {
        guard let uptime, reading.uptime >= uptime else { return false }
        return abs(reading.date.timeIntervalSince(start) - (reading.uptime - uptime)) > Self.clockTolerance
    }

    /// The pause ended now: by the date, or by the running time since the tap (since the restart, after one) if that is later.
    public func ended(at reading: PauseReading) -> PrivateStretch {
        guard let uptime else { return self }
        let lasted = reading.uptime < uptime ? reading.uptime : reading.uptime - uptime
        return PrivateStretch(start: start, end: max(reading.date, start.addingTimeInterval(lasted)), clockChanged: clockMoved(at: reading))
    }

    /// How long the pause has lasted, for the screen: what ending it now would save.
    public func duration(at reading: PauseReading) -> TimeInterval {
        let pause = ended(at: reading)
        return pause.end.map { $0.timeIntervalSince(pause.start) } ?? 0
    }

    /// Whether the file may hold it: real times, in order, with the running time only on a running pause.
    var isValid: Bool {
        let real = Date.distantPast...Date.distantFuture
        guard real.contains(start) else { return false }
        // 30 years of running time.
        guard let end else { return changed == nil && uptime.map { (0...1e9).contains($0) } ?? false }
        return real.contains(end) && start < end && uptime == nil && changed != false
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

/// One tap on Pause or Resume: what to write (`PrivateSwitches.pause`, `resume`).
public struct PauseChange: Sendable {
    public let number: Int
    /// True for Pause, false for Resume.
    public let starts: Bool
    /// What the change writes: the running pause, or the finished one, whole.
    public let stretch: PrivateStretch

    public func write(to library: AssistantLibrary) throws {
        if starts { try library.startPause(stretch) } else { try library.endPause(as: stretch) }
    }
}

extension PrivateSwitches {
    /// The pause to show as running: saved or only held, until its end is saved. While this has one, no other can start.
    public func runningPause(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PrivateStretch? {
        pending.effective(marks).runningPause
    }

    /// Whether Resume was tapped and isn't saved yet. The pause still shows, and counts, as running.
    public var isEndingPause: Bool { asked(.pause) == false }

    /// What went wrong with the last Pause or Resume, and that the pause isn't saved when the file has none.
    public func pauseProblem(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> String? {
        guard runningPause(marks: marks, pending: pending) != nil, let message = problem(.pause) else { return nil }
        let unsaved = asked(.pause) == nil && marks.runningPause == nil && !message.contains(PauseWording.untilClosed)
        return unsaved ? message + " " + PauseWording.untilClosed : message
    }

    /// Finished pauses, newest first, without one being removed.
    public func finishedPauses(marks: PrivateMarkSet) -> [PrivateStretch] {
        marks.stretches.filter { !$0.isRunning && isOn(.finishedPause($0), marks: marks) }.sorted { $0.start > $1.start }
    }

    /// The owner tapped Pause. It is held from here on, before anything is written. Nil while a pause is running or ending.
    public mutating func pause(at reading: PauseReading, marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard runningPause(marks: marks, pending: pending) == nil else { return nil }
        let pause = PrivateStretch(startingAt: reading)
        pending.hold(PrivateMarkSet(stretches: [pause]), key: Subject.pause.key)
        return PauseChange(number: request(true, .pause), starts: true, stretch: pause)
    }

    /// Writes a pause again whose first write failed, from its first tap.
    public mutating func pauseAgain(marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard asked(.pause) == nil, marks.runningPause == nil, let held = runningPause(marks: marks, pending: pending) else { return nil }
        return PauseChange(number: request(true, .pause), starts: true, stretch: held)
    }

    /// The owner tapped Resume. The pause keeps running, by its own hold or the file, until its end is saved (`finish`), so
    /// a failed write changes nothing. Nil when nothing is running or the pause is ending already.
    public mutating func resume(at reading: PauseReading, marks: PrivateMarkSet, pending: PendingPrivateMarks) -> PauseChange? {
        guard !isEndingPause, let running = runningPause(marks: marks, pending: pending) else { return nil }
        return PauseChange(number: request(false, .pause), starts: false, stretch: running.ended(at: reading))
    }

    /// A pause's write ended. Call after `written`, before the file is read again.
    public func finish(_ change: PauseChange, failure: String?, pending: PendingPrivateMarks) {
        if !change.starts, failure == nil { pending.release(key: Subject.pause.key) }
    }
}

/// What the pause screens say, kept here so tests can hold it to the truth: the Pendant never stops recording.
public enum PauseWording {
    public static let keepsRecording = "The Pendant keeps recording. Keeper still copies and keeps the audio."
    public static let before = "Marks time as Private until you resume. The Pendant keeps recording, and Keeper still copies and keeps the audio."
    public static let partly = "A recording only partly inside a pause is Private as a whole."
    public static let margin = "Keeper adds 2 minutes on each side of a pause, because the Pendant's clock and the iPhone's can differ."
    public static let flatBattery = "If the Pendant's battery ran flat, its clock can be wrong until the next sync, and a pause can miss what it recorded. Mark those recordings Private yourself."
    public static let turnOff = "To stop the recording itself, turn the Pendant off with its button."
    public static let removeWarning = "Keeper can use the words from this time again in Ask, recaps, to-dos and conversation cards, unless another Private mark covers them."
    public static let ending = "Ending…"
    public static let clockChanged = "Your iPhone's clock changed during this pause, or the iPhone restarted, so the pause may look longer than it was. If the times look wrong, mark the day Private too."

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
