import Foundation
@testable import PendantModels
import Testing

// Pause: time marked Private as it happens (PrivatePause.swift). Synthetic data only.

/// Seconds after 2026-12-24 14:00:00 UTC.
private func at(_ seconds: TimeInterval) -> Date {
    ISO8601DateFormatter().date(from: "2026-12-24T14:00:00Z")!.addingTimeInterval(seconds)
}

/// The date and the running time together: the iPhone started 50,000 seconds before 14:00.
private func reading(_ seconds: TimeInterval, uptime: TimeInterval? = nil) -> PauseReading {
    PauseReading(date: at(seconds), uptime: uptime ?? 50_000 + seconds)
}

private func finished(_ from: TimeInterval, _ to: TimeInterval, later: TimeInterval? = nil) -> PrivateStretch {
    PrivateStretch(start: at(from), end: at(to), laterStart: later.map(at))
}

private func id(_ page: UInt32) -> String { "dev:1:e1:\(page):0" }

/// An archive and its transcripts, one recording a page, which can gain pages as a sync does.
private final class PauseArchive: TranscriptSourceReader, @unchecked Sendable {
    private let lock = NSLock()
    private var spans: [UInt32: DateInterval] = [:]
    let index = ArchivePageIndex()

    func sync(_ page: UInt32, _ from: TimeInterval, _ to: TimeInterval) {
        lock.withLock { spans[page] = DateInterval(start: at(from), end: at(to)) }
        index.archiveDidChange()
        scan()
    }

    func scan(unknownDates: [RecordingRange] = []) {
        let pages = lock.withLock { spans }.map { ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0.key, span: $0.value) }
        index.publish(ArchivePageClock(pages: pages, unknownDates: unknownDates), from: index.beginScan())
    }

    func sources(of ids: Set<String>) async -> [String: TranscriptSource] {
        var result: [String: TranscriptSource] = [:]
        for id in ids {
            guard let range = RecordingRange(recordingID: id), lock.withLock({ spans[range.firstPage] }) != nil else { continue }
            result[id] = TranscriptSource(range: range, endKnown: true, span: nil)
        }
        return result
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = reading(0)
    var now: PauseReading {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Keeper's screen state in the app's own order (`KeeperAIState`): tap and hold, write, then read the file again.
/// `write` and `reload` are separate, so a test can tap in between.
private final class Phone {
    let support = FileManager.default.temporaryDirectory.appending(path: "pause-\(UUID().uuidString)", directoryHint: .isDirectory)
    let library: AssistantLibrary
    let recorder = PauseArchive()
    let clock = Clock()
    var pending = PendingPrivateMarks()
    var switches = PrivateSwitches()
    var marks = PrivateMarkSet()
    private var queue: [PauseChange] = []

    init() { library = AssistantLibrary(support: support) }
    deinit { try? FileManager.default.removeItem(at: support) }

    var file: URL { support.appending(path: AssistantLibrary.folderName).appending(path: "private-marks.json") }
    var privacy: StoredPrivacyMarks {
        StoredPrivacyMarks(library: library, transcripts: recorder, archive: recorder.index, pending: pending, clock: { [clock] in clock.now })
    }
    var running: PrivateStretch? { switches.runningPause(marks: marks, pending: pending) }
    var problem: String? { switches.pauseProblem(marks: marks, pending: pending) }

    @discardableResult func pause(_ now: PauseReading) -> Bool {
        clock.now = now
        guard let change = switches.pause(at: now, marks: marks, pending: pending) else { return false }
        queue.append(change)
        return true
    }

    @discardableResult func resume(_ now: PauseReading) -> PauseChange? {
        clock.now = now
        guard let change = switches.resume(at: now, marks: marks, pending: pending) else { return nil }
        queue.append(change)
        return change
    }

    /// What the app does at launch, in the foreground, at a clock change and before it sets the Pendant's clock.
    func readClock(_ now: PauseReading) {
        clock.now = now
        pending.note(now)
        _ = try? library.savePauseClock(pending.readings)
    }

    func saveAgain() -> Bool {
        guard let change = switches.pauseAgain(marks: marks, pending: pending) else { return false }
        queue.append(change)
        return true
    }

    /// Writes the oldest queued tap, or fails it as a full disk would.
    func write(failing: String? = nil) {
        let change = queue.removeFirst()
        var failure = failing
        if failure == nil {
            do { try change.write(to: library) } catch { failure = AssistantLibrary.describe(error) }
        }
        switches.written(change.number, change.starts, .pause, failure: failure)
        switches.finish(change, failure: failure, pending: pending)
    }

    func reload() throws {
        let written = switches.changesWritten
        let stored = try library.loadPrivateMarks()
        switches.loaded(written: written)
        marks = stored
        pending.settle(with: stored, waiting: switches.waiting)
    }

    func save(failing: String? = nil) throws {
        while !queue.isEmpty { write(failing: failing) }
        try reload()
    }

    /// Force-quit and open again: only the file is left.
    func relaunch() throws {
        pending = PendingPrivateMarks()
        switches = PrivateSwitches()
        marks = PrivateMarkSet()
        try reload()
    }

    func isPrivate(_ page: UInt32) async -> Bool { await privacy.privateRecordings(among: [id(page)]) == [id(page)] }
    func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
}

@Suite struct PrivatePauseTests {
    // MARK: What a pause covers

    /// No day is marked. Audio before and after stays usable; audio across, inside and synced later is Private.
    @Test func aPauseAloneCoversItsTimeWhenever() async throws {
        let phone = Phone()
        phone.recorder.sync(1, -3000, -1000)
        phone.recorder.sync(2, -1000, 300)
        #expect(await phone.isPrivate(2) == false)
        #expect(await phone.privacy.dependsOnArchive() == false)
        phone.pause(reading(0))
        try phone.save()
        phone.recorder.sync(3, 600, 900)
        #expect(await phone.isPrivate(1) == false)
        #expect(await phone.isPrivate(2))
        #expect(await phone.isPrivate(3))
        #expect(await phone.privacy.dependsOnArchive())
        phone.resume(reading(3600))
        try phone.save()
        // Synced a day after Resume: judged by when it was recorded.
        phone.clock.now = reading(90_000)
        phone.recorder.sync(4, 3000, 3300)
        phone.recorder.sync(5, 3500, 5000)
        phone.recorder.sync(6, 4000, 5000)
        for (page, expected) in [(1, false), (2, true), (3, true), (4, true), (5, true), (6, false)] as [(UInt32, Bool)] {
            #expect(await phone.isPrivate(page) == expected, "page \(page)")
        }
    }

    /// Two minutes on each side, to the second.
    @Test func theMarginIsTwoMinutesOnEachSide() async throws {
        #expect(PrivateStretch.margin == 120)
        let phone = Phone()
        phone.pause(reading(0))
        phone.resume(reading(600))
        try phone.save()
        phone.recorder.sync(1, -400, -121)
        phone.recorder.sync(2, -400, -120)
        phone.recorder.sync(3, 719, 900)
        phone.recorder.sync(4, 720, 900)
        #expect(await phone.isPrivate(1) == false)
        #expect(await phone.isPrivate(2))
        #expect(await phone.isPrivate(3))
        #expect(await phone.isPrivate(4) == false)
    }

    /// Without a current scan nothing's time is known, so with a pause and no marked day everything is refused.
    @Test func aPauseNeedsACurrentScan() async throws {
        let phone = Phone()
        phone.recorder.sync(1, -9000, -8000)
        phone.pause(reading(0))
        phone.resume(reading(600))
        try phone.save()
        #expect(await phone.privacy.unavailable() == nil)
        #expect(await phone.isPrivate(1) == false)
        phone.recorder.index.archiveDidChange()
        #expect(await phone.privacy.unavailable() == StoredPrivacyMarks.stillChecking)
        #expect(await phone.isPrivate(1))
    }

    @Test func undatedPagesStayPrivateWithAndWithoutAPause() async throws {
        let phone = Phone()
        phone.recorder.sync(1, -9000, -8000)
        phone.recorder.scan(unknownDates: [.pages(device: "dev", session: 1, epoch: "e1", first: 1, last: 1)])
        #expect(await phone.isPrivate(1))
        phone.pause(reading(0))
        phone.resume(reading(600))
        try phone.save()
        #expect(await phone.isPrivate(1))
    }

    // MARK: The tap, the write and the restart

    @Test func aPauseCountsFromTheTapBeforeItIsWritten() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 0, 60)
        let epoch = phone.pending.epoch.value
        phone.pause(reading(0))
        #expect(phone.pending.epoch.value != epoch)
        #expect(!FileManager.default.fileExists(atPath: phone.file.path))
        #expect(await phone.isPrivate(1))
        #expect(phone.running != nil)
        try phone.save()
        #expect(phone.pending.isEmpty)
        #expect(await phone.isPrivate(1))
    }

    /// Nothing but Resume ends it: not a restart of Keeper or the iPhone, nor time passing.
    @Test func anOpenPauseSurvivesARestart() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        try phone.relaunch()
        #expect(phone.running?.start == at(0))
        // The iPhone restarted too: its running time starts again.
        let later = reading(40 * 86_400, uptime: 30)
        phone.clock.now = later
        phone.recorder.sync(1, 39 * 86_400, 39 * 86_400 + 60)
        #expect(await phone.isPrivate(1))
        #expect(phone.running?.duration(at: later) == TimeInterval(40 * 86_400))
        phone.resume(later)
        try phone.save()
        #expect(phone.marks.stretches == [finished(0, 40 * 86_400)])
    }

    /// Pause wasn't saved: still on, says so, and ends with the process. Saving again keeps the first tap's time.
    @Test func aFailedPauseLastsUntilKeeperClosesAndCanBeSavedAgain() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 100, 200)
        phone.pause(reading(0))
        try phone.save(failing: "The disk is full")
        #expect(phone.running?.start == at(0))
        #expect(phone.problem == "Pause wasn't saved: The disk is full. This pause isn't saved, so it lasts only until Keeper closes. Try again.")
        #expect(await phone.isPrivate(1))
        phone.clock.now = reading(500)
        #expect(phone.pause(reading(500)) == false)
        #expect(phone.saveAgain())
        #expect(phone.saveAgain() == false)
        try phone.save()
        #expect(phone.problem == nil)
        #expect(phone.pending.isEmpty)
        #expect(phone.marks.runningPause?.start == at(0))
        #expect(phone.saveAgain() == false)
        // Once Resume is tapped, saving again must not start the pause anew.
        phone.resume(reading(600))
        #expect(phone.saveAgain() == false)
        try phone.save()
        #expect(phone.running == nil)

        let other = Phone()
        other.recorder.sync(1, 100, 200)
        other.pause(reading(0))
        try other.save(failing: "The disk is full")
        try other.relaunch()
        #expect(other.running == nil)
        #expect(await other.isPrivate(1) == false)
    }

    /// Pause wasn't saved but Resume is: the whole pause is in the file.
    @Test func resumeSavesAPauseWhoseFirstWriteFailed() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 100, 200)
        phone.recorder.sync(2, 5000, 5100)
        phone.pause(reading(0))
        try phone.save(failing: "The disk is full")
        phone.resume(reading(600))
        #expect(await phone.isPrivate(2), "still held until the end is saved")
        try phone.save()
        #expect(phone.running == nil && phone.problem == nil && phone.pending.isEmpty)
        try phone.relaunch()
        #expect(phone.marks.stretches == [finished(0, 600)])
        #expect(await phone.isPrivate(1))
        #expect(await phone.isPrivate(2) == false)
    }

    /// Resume wasn't saved: the pause stays on and the screen says so.
    @Test func aFailedResumeLeavesThePauseOn() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 5000, 5100)
        phone.pause(reading(0))
        try phone.save()
        phone.resume(reading(600))
        try phone.save(failing: "The disk is full")
        #expect(phone.running?.start == at(0))
        #expect(phone.problem == "The pause wasn't ended: The disk is full. It stays on. Try again.")
        #expect(await phone.isPrivate(1))
        try phone.relaunch()
        #expect(phone.running?.start == at(0))
        phone.resume(reading(900))
        try phone.save()
        #expect(phone.marks.stretches == [finished(0, 900)])
        #expect(await phone.isPrivate(1) == false)

        // Neither write worked: on, and only until Keeper closes.
        let neither = Phone()
        neither.pause(reading(0))
        try neither.save(failing: "Full")
        neither.resume(reading(600))
        try neither.save(failing: "Full")
        #expect(neither.running?.start == at(0))
        #expect(neither.problem?.contains("It stays on.") == true)
        #expect(neither.problem?.contains("only until Keeper closes") == true)
        #expect(neither.saveAgain())
    }

    // MARK: Quick taps

    @Test func aDoubleTapIsOneTap() {
        var taps = PauseTaps()
        // In the last one the date moved back. The running time decides.
        let accepted = [reading(0), reading(0.3), reading(0.99), reading(1), reading(-900, uptime: 50_001.5)].map { taps.accept(at: $0) }
        #expect(accepted == [true, false, false, true, false])
    }

    /// Pause, Pause: one running pause, from the first tap, whether or not the first was written in between.
    @Test func aSecondPauseNeverOpensAnother() throws {
        let phone = Phone()
        #expect(phone.pause(reading(0)))
        #expect(!phone.pause(reading(2)))
        try phone.save()
        #expect(!phone.pause(reading(4)))
        #expect(phone.marks.stretches.count == 1)
        #expect(phone.marks.runningPause?.start == at(0))
        // And the file itself takes no second one, whoever asks.
        try phone.library.startPause(PrivateStretch(startingAt: reading(50)))
        #expect(try phone.library.loadPrivateMarks().stretches.map(\.start) == [at(0)])
        // A pause starts running and ends finished, or nothing is written.
        #expect(throws: AssistantLibraryError.self) { try phone.library.startPause(finished(50, 60)) }
        #expect(throws: AssistantLibraryError.self) { try phone.library.endPause(as: PrivateStretch(startingAt: reading(50))) }
        #expect(try phone.library.loadPrivateMarks().runningPause?.start == at(0))
        // Ending it from a later start keeps the time since the first tap.
        try phone.library.endPause(as: finished(50, 600))
        #expect(try phone.library.loadPrivateMarks().stretches == [finished(0, 600)])
    }

    /// From the tap on Resume until its end is saved the pause still runs, and neither button does anything.
    @Test func aPauseIsEndingUntilItsEndIsSaved() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 10, 20)
        phone.recorder.sync(2, 9000, 9100)
        #expect(!phone.switches.isEndingPause)
        phone.pause(reading(0))
        #expect(!phone.switches.isEndingPause)
        phone.resume(reading(600))
        for step in 0..<2 {
            #expect(phone.running?.start == at(0) && phone.switches.isEndingPause, "before write \(step)")
            #expect(!phone.pause(reading(3000)))
            #expect(phone.resume(reading(3000)) == nil)
            #expect(!phone.saveAgain())
            #expect(await phone.isPrivate(2), "before write \(step)")
            phone.write()
        }
        try phone.reload()
        #expect(phone.running == nil && phone.pending.isEmpty && !phone.switches.isEndingPause)
        #expect(phone.marks.stretches == [finished(0, 600)])
        #expect(await phone.isPrivate(1))
        #expect(await phone.isPrivate(2) == false)
        #expect(phone.pause(reading(3000)))

        // A failed Resume gives the button back.
        try phone.save()
        phone.resume(reading(3600))
        #expect(phone.switches.isEndingPause)
        try phone.save(failing: "Full")
        #expect(phone.running?.start == at(3000) && !phone.switches.isEndingPause)
        #expect(phone.pending.isEmpty)
    }

    /// A read that began before the newest Pause was written shows the old running pause. It settles nothing.
    @Test func aStaleReadDropsNoHold() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 9000, 9100)
        phone.pause(reading(0))
        try phone.save()
        let stale = try phone.library.loadPrivateMarks()
        let written = phone.switches.changesWritten
        phone.resume(reading(600))
        try phone.save()
        phone.pause(reading(3000))
        phone.switches.loaded(written: written)
        phone.pending.settle(with: stale, waiting: phone.switches.waiting)
        #expect(await phone.isPrivate(1))
        #expect(phone.running?.start == at(3000))
    }

    // MARK: Clocks

    /// The iPhone's clock went back an hour and a half in a one-hour pause, so Resume reads earlier than Pause.
    @Test func aClockMovedBeforeTheStartNeverReversesThePause() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        let end = reading(-1800, uptime: 53_600)
        // While it runs, audio timed by the new clock counts already.
        phone.clock.now = end
        phone.recorder.sync(1, -5300, -5200)
        phone.recorder.sync(2, 3500, 3550)
        phone.recorder.sync(3, -5800, -5600)
        phone.recorder.sync(4, 3800, 3900)
        #expect(await phone.isPrivate(1))
        phone.resume(end)
        try phone.save()
        // By the new clock it ran from -5400 to -1800; by the old one from 0 to 3600.
        #expect(phone.marks.stretches == [finished(-5400, 3600, later: 0)])
        #expect(await phone.isPrivate(1))
        #expect(await phone.isPrivate(2))
        #expect(await phone.isPrivate(3) == false)
        #expect(await phone.isPrivate(4) == false)
    }

    /// Moved back by less than the pause: the end is after the start, yet both clocks' times are covered.
    @Test func aClockMovedBackALittleStillCoversBothTimes() throws {
        let running = PrivateStretch(startingAt: reading(0))
        let end = reading(600, uptime: 51_800)
        #expect(running.ended(at: end) == finished(-1200, 1800, later: 0))
        #expect(running.ended(at: end).clockChanged)
    }

    /// The iPhone restarted and its clock reads before the start: how long the pause was is unknown, and the result is
    /// still in order, covers both readings and is reported.
    @Test func aRestartWithAnEarlierClockIsStillInOrder() {
        let running = PrivateStretch(startingAt: reading(0))
        let end = reading(-3600, uptime: 60)
        #expect(running.ended(at: end) == finished(-3660, 60, later: 0))
        #expect(running.ended(at: PauseReading(date: at(-40), uptime: 0)) == finished(-40, 0, later: 0))
    }

    /// Ordinary time corrections change nothing.
    @Test func ordinaryClocksGiveExactlyTheTaps() {
        let running = PrivateStretch(startingAt: PauseReading(date: at(0.7), uptime: 50_000.7))
        #expect(running.start == at(0))
        for (end, expected) in [(reading(600.2), 601.0), (reading(600, uptime: 50_629), 600), (reading(600, uptime: 50_571), 600)] {
            #expect(running.seen(at: end) == running)
            #expect(running.ended(at: end) == finished(0, expected))
        }
        #expect(running.ended(at: reading(0.7)) == finished(0, 1))
        // Set back a few seconds, as an ordinary correction does: the end never falls before the start.
        #expect(running.ended(at: reading(-3, uptime: 50_001)) == finished(0, 1))
    }

    /// A pause is two absolute times, so daylight saving and travel change nothing. 2026-11-01 06:30 UTC is 01:30 in
    /// Chicago before the clocks go back, and 07:30 UTC is 01:30 again.
    @Test func daylightSavingAndTravelChangeNothing() throws {
        let iso = ISO8601DateFormatter()
        let first = try #require(iso.date(from: "2026-11-01T06:30:00Z")), second = try #require(iso.date(from: "2026-11-01T07:30:00Z"))
        let running = PrivateStretch(startingAt: PauseReading(date: first, uptime: 100))
        let ended = running.ended(at: PauseReading(date: second, uptime: 3700))
        #expect(ended == PrivateStretch(start: first, end: second))
        #expect(ended.duration(at: .now()) == 3600)
        let marks = PrivateMarkSet(stretches: [ended])
        let text = String(decoding: try AssistantLibrary.encodeMarks(marks), as: UTF8.self)
        #expect(!text.contains("timeZone"))
        #expect(marks.coveredIntervals == [DateInterval(start: first.addingTimeInterval(-120), end: second.addingTimeInterval(120))])
    }

    // MARK: Beside the other marks

    /// Day and recording switches turned on and off during and after a pause leave it alone, and it leaves them alone.
    @Test func theOtherSwitchesAndPausesNeverTouchEachOther() async throws {
        let phone = Phone()
        let utc = TimeZone(identifier: "UTC")!
        let shown = try #require(PrivateDayMark.interval(of: "2026-12-24", in: utc))
        let range = RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: 1, last: 1)
        phone.recorder.sync(1, 100, 200)
        for resumed in [false, true] {
            if !resumed { phone.pause(reading(0)) } else { phone.resume(reading(600)) }
            try phone.save()
            let pauses = phone.marks.stretches
            try phone.library.setPrivate(true, day: "2026-12-24", timeZone: utc)
            try phone.library.setPrivate(true, range: range)
            try phone.library.setPrivate(false, day: "2026-12-24", timeZone: utc)
            try phone.library.setPrivate(false, range: range)
            phone.pending.releaseDay("2026-12-24", shown: shown, timeZone: "UTC")
            phone.pending.subtract(range)
            try phone.reload()
            #expect(phone.marks == PrivateMarkSet(stretches: pauses))
            #expect(await phone.isPrivate(1))
            // The switches show off, and the pause that keeps it Private is there to name.
            #expect(!phone.switches.isOn(.day("2026-12-24", shown: shown, timeZone: "UTC"), marks: phone.marks))
            #expect(!phone.switches.isOn(.recording(range), marks: phone.marks))
            #expect(phone.marks.pauses(covering: shown) == Array(pauses))
            #expect(phone.marks.pauses(covering: DateInterval(start: at(100), end: at(200))) == Array(pauses))
            #expect(phone.marks.pauses(covering: DateInterval(start: at(-900), end: at(-121))).isEmpty)
        }
        try phone.library.setPrivate(true, day: "2026-12-24", timeZone: utc)
        try phone.library.removePause(finished(0, 600))
        #expect(try phone.library.loadPrivateMarks().days == ["2026-12-24"])
        #expect(await phone.isPrivate(1))
    }

    /// Removing a mistaken pause frees exactly its time. A running pause can't be removed, and a failure says so.
    @Test func removingAFinishedPauseUncoversOnlyIt() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 100, 200)
        phone.recorder.sync(2, 5100, 5200)
        phone.pause(reading(0))
        phone.resume(reading(600))
        try phone.save()
        phone.pause(reading(5000))
        try phone.save()
        let wrong = finished(0, 600)
        #expect(phone.switches.finishedPauses(marks: phone.marks) == [wrong])

        var number = phone.switches.request(false, .finishedPause(wrong))
        #expect(phone.switches.finishedPauses(marks: phone.marks).isEmpty)
        phone.switches.written(number, false, .finishedPause(wrong), failure: "The disk is full")
        try phone.reload()
        #expect(phone.switches.finishedPauses(marks: phone.marks) == [wrong])
        #expect(phone.switches.problem(.finishedPause(wrong)) == "The pause wasn't removed: The disk is full. Try again.")
        #expect(await phone.isPrivate(1))

        number = phone.switches.request(false, .finishedPause(wrong))
        try phone.library.removePause(wrong)
        phone.switches.written(number, false, .finishedPause(wrong), failure: nil)
        try phone.reload()
        #expect(await phone.isPrivate(1) == false)
        #expect(await phone.isPrivate(2))
        let running = try #require(phone.marks.runningPause)
        try phone.library.removePause(running)
        #expect(try phone.library.loadPrivateMarks().runningPause == running)
    }

    /// Imported history follows `privateDayStretches`: pauses count there, held ones too, with their margin.
    @Test func theStretchesForImportedHistoryIncludePauses() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        #expect(await phone.privacy.privateDayStretches() == [DateInterval(start: at(-120), end: .distantFuture)])
        phone.resume(reading(600))
        try phone.save()
        #expect(await phone.privacy.privateDayStretches() == [DateInterval(start: at(-120), end: at(720))])
    }

    /// The outbound gate refuses a paused recording, and a decision taken before the tap is no longer current.
    @Test func theOutboundGateRefusesAPausedRecording() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 100, 200)
        phone.recorder.sync(2, -9000, -8000)
        let config = """
        { "schema": 1, "providers": [{ "id": "cloud", "kind": "anthropic", "name": "Cloud", "baseURL": "https://api.anthropic.com",
          "price": { "in": 3, "out": 15 }, "models": [{ "id": "claude", "context": 200000 }] }], "routes": {} }
        """
        let spec = try #require(try phone.library.loadCatalog(defaults: Data(config.utf8)).provider("cloud"))
        let url = try #require(URL(string: "https://api.anthropic.com/v1/messages"))
        let gate = phone.privacy.outboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] })
        func refusal(_ page: UInt32) async -> OutboundRefusal? {
            await gate.verdicts(provider: spec, url: url, purpose: .feature(.ask, background: false, sources: .recordings([id(page)]))).foreground
        }
        let before = await gate.verdicts(provider: spec, url: url,
                                         purpose: .feature(.ask, background: false, sources: .recordings([id(1)])))
        #expect(before.foreground == nil && gate.isCurrent(before))
        phone.pause(reading(0))
        #expect(!gate.isCurrent(before))
        #expect(await refusal(1) == .privateMaterial)
        #expect(await refusal(2) == nil)
    }

    // MARK: The file

    /// Schema 4 with no pause, 5 with one, and 4 again once the last is removed.
    @Test func schemaFiveIsWrittenOnlyWhileThereIsAPause() throws {
        let phone = Phone()
        try phone.library.setPrivate(true, day: "2026-12-01", timeZone: TimeZone(identifier: "UTC")!)
        #expect(try phone.text().contains(#""schema" : 4"#))
        #expect(!(try phone.text().contains("pauses")))
        phone.pause(reading(0))
        try phone.save()
        #expect(try phone.text().contains(#""schema" : 5"#))
        phone.resume(reading(600))
        try phone.save()
        #expect(try phone.text().contains(#""schema" : 5"#))
        #expect(!(try phone.text().contains("uptime")))
        try phone.library.removePause(finished(0, 600))
        #expect(try phone.text().contains(#""schema" : 4"#))
        #expect(try phone.library.loadPrivateMarks().days == ["2026-12-01"])
    }

    /// Schemas 1 to 4 are still read, and a pause added to one keeps its marks.
    @Test(arguments: [#"{"schema": 1, "days": ["2026-12-02"], "recordings": ["dev:1:e1:16:37"]}"#,
                      #"{"schema": 2, "days": [{"day": "2026-12-02", "timeZone": "America/Chicago"}], "recordings": ["dev:1:e1:16:37"]}"#,
                      #"{"schema": 3, "days": [{"day": "2026-12-02"}], "recordings": [{"id": "dev:1:e1:16:37", "lastPage": 20}]}"#,
                      #"{"schema": 4, "days": [{"day": "2026-12-02"}], "recordings": [{"device": "dev", "session": 1, "epoch": "e1", "start": {"page": 1, "packet": 0}, "end": {"page": 2, "packet": 0}}]}"#])
    func olderFilesKeepTheirMarksWhenAPauseIsAdded(_ text: String) throws {
        let phone = Phone()
        try phone.library.save(Data("{}".utf8), name: AssistantLibrary.discoveredModelsName)
        try Data(text.utf8).write(to: phone.file)
        let before = try phone.library.loadPrivateMarks()
        #expect(before.days == ["2026-12-02"] && before.recordingRanges.count == 1)
        phone.pause(reading(0))
        try phone.save()
        #expect(phone.marks.dayMarks == before.dayMarks)
        #expect(phone.marks.recordingRanges == before.recordingRanges)
        #expect(phone.marks.runningPause?.start == at(0))
    }

    /// A damaged pause makes the whole file unreadable: everything is Private and the file is left as it is.
    @Test(arguments: [#"[]"#, #"[{}]"#, #"[{"start": 100, "end": 50}]"#, #"[{"start": 100, "end": 100}]"#, #"[{"start": 100}]"#,
                      #"[{"start": 100, "uptime": 2e9}]"#, #"[{"start": 100, "uptime": -2e9}]"#,
                      #"[{"start": 100, "uptime": 5, "laterStart": 100}]"#, #"[{"start": 100, "end": 200, "laterStart": 201}]"#, #"[{"start": 100, "end": 200, "uptime": 5}]"#, #"[{"start": 1e300, "uptime": 5}]"#,
                      #"[{"start": 100, "end": 1e300}]"#, #"[{"start": 100, "uptime": 5}, {"start": 200, "uptime": 6}]"#, #""none""#])
    func aDamagedPauseMakesEverythingPrivate(_ pauses: String) async throws {
        let phone = Phone()
        phone.recorder.sync(1, -9000, -8000)
        try phone.library.save(Data("{}".utf8), name: AssistantLibrary.discoveredModelsName)
        let data = Data(#"{"schema": 5, "days": [], "recordings": [], "pauses": \#(pauses)}"#.utf8)
        try data.write(to: phone.file)
        #expect(throws: AssistantLibraryError.self) { try phone.library.loadPrivateMarks() }
        #expect(await phone.isPrivate(1))
        #expect(await phone.privacy.privateDayStretches() == nil)
        // A tap can't be written, so it is held and said to be unsaved. Nothing overwrites the file.
        phone.pause(reading(0))
        phone.write()
        #expect(try Data(contentsOf: phone.file) == data)
        phone.switches.loaded(written: phone.switches.changesWritten)
        #expect(phone.problem?.contains("only until Keeper closes") == true)
    }

    /// The marks file is full: the pause is refused whole, held, and said to be unsaved.
    @Test func aFullFileKeepsThePauseHeld() async throws {
        let phone = Phone()
        phone.recorder.sync(90_001, 10, 20)
        func ranges(_ count: UInt32) -> [RecordingRange] {
            (0..<count).map { .pages(device: "dev", session: 1, epoch: "e1", first: $0 * 2, last: $0 * 2) }
        }
        let limit = AssistantLibrary.sizeLimit(AssistantLibrary.privateMarksName)
        let each = try AssistantLibrary.encodeMarks(PrivateMarkSet(recordingRanges: ranges(4000))).count / 4000
        var count = UInt32(limit / each) + 50
        var data = try AssistantLibrary.encodeMarks(PrivateMarkSet(recordingRanges: ranges(count)))
        while data.count > limit {
            count -= UInt32(max(1, (data.count - limit) / each))
            data = try AssistantLibrary.encodeMarks(PrivateMarkSet(recordingRanges: ranges(count)))
        }
        // One long name uses up what is left.
        try #require(limit - data.count < 400)
        let filler = String(repeating: "x", count: 80)
        while true {
            var set = try AssistantLibrary.decodeMarks(data)
            let used = UInt32(set.recordingRanges.count)
            set.mark(.pages(device: used % 2 == 0 ? filler : "dev", session: 1 + used, epoch: "e1", first: 0, last: 0))
            let more = try AssistantLibrary.encodeMarks(set)
            guard more.count <= limit else { break }
            data = more
        }
        try phone.library.save(Data("{}".utf8), name: AssistantLibrary.discoveredModelsName)
        try data.write(to: phone.file)
        if limit - data.count >= 120 { try phone.library.setPrivate(true, day: "2026-12-01", timeZone: TimeZone(identifier: "UTC")!) }
        let full = try Data(contentsOf: phone.file)
        phone.pause(reading(0))
        try phone.save()
        #expect(phone.problem?.contains("Private marks are full") == true)
        #expect(try Data(contentsOf: phone.file) == full)
        #expect(await phone.isPrivate(90_001))
    }

    // MARK: Words

    /// The Pendant never stops recording, and no text suggests that it does.
    @Test func theWordsSayThePendantKeepsRecording() {
        #expect(PauseWording.before.contains("The Pendant keeps recording, and Keeper still copies and keeps the audio."))
        #expect(PauseWording.keepsRecording.contains("The Pendant keeps recording"))
        #expect(PauseWording.margin.contains("\(Int(PrivateStretch.margin / 60)) minutes"))
        for (seconds, words) in [(-5, "less than a minute"), (59, "less than a minute"), (60, "1 min"), (3600, "1 hr"), (11_100, "3 hr 5 min"),
                                 (86_400, "1 day"), (187_300, "2 days 4 hr")] as [(TimeInterval, String)] {
            #expect(PauseWording.length(seconds) == words)
        }
    }
}

// MARK: Review round 1 (PR #111)

/// Hands over its sources only after `during` has run, as if the owner tapped while they were read.
private struct SlowSources: TranscriptSourceReader {
    let base: PauseArchive
    let during: @Sendable () -> Void
    func sources(of ids: Set<String>) async -> [String: TranscriptSource] {
        let read = await base.sources(of: ids)
        during()
        return read
    }
}

/// The problems the two reviews reproduced, and the rules that fix them.
@Suite struct PauseRound1Tests {
    /// Pause A and its Resume fail and Pause B is tapped: A's time and its message were lost.
    @Test func aFailedPauseIsNeverReplacedByTheNext() async throws {
        let phone = Phone()
        phone.recorder.sync(1, 100, 200)
        phone.pause(reading(0))
        try phone.save(failing: "Full")
        phone.resume(reading(600))
        phone.pause(reading(3000))
        phone.write(failing: "Full")
        try phone.save()
        #expect(phone.problem != nil)
        phone.resume(reading(4000))
        try phone.save()
        #expect(phone.problem == nil)
        try phone.relaunch()
        #expect(await phone.isPrivate(1))
    }

    /// A failed Resume under a moved clock left a finished pause held that no screen listed.
    @Test func aFailedResumeLeavesNothingBehind() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.resume(reading(-1800, uptime: 53_600))
        try phone.save(failing: "Full")
        phone.resume(reading(4000))
        try phone.save()
        #expect(phone.pending.isEmpty)
        #expect(phone.pending.snapshot.stretches.isEmpty)
        // The clock as it was at the failed tap still counts.
        #expect(phone.marks.stretches == [finished(-5400, 4000, later: 0)])
    }

    /// Clock back an hour, audio stamped, clock restored: that audio stays Private, during the pause and after.
    @Test func audioTimedByAMovedClockStaysPrivateOnceItIsRestored() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.clock.now = reading(-3000, uptime: 50_600)
        phone.recorder.sync(1, -2900, -2800)
        #expect(await phone.isPrivate(1))
        phone.clock.now = reading(1200)
        #expect(await phone.isPrivate(1), "while the pause is on")
        phone.resume(reading(1800))
        try phone.save()
        #expect(await phone.isPrivate(1), "after Resume")
    }

    /// The same when Keeper closes while the clock is wrong: the check itself saved it.
    @Test func aMovedClockIsSavedInCaseKeeperCloses() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.clock.now = reading(-3000, uptime: 50_600)
        phone.recorder.sync(1, -2900, -2800)
        #expect(await phone.isPrivate(1))
        try phone.relaunch()
        phone.clock.now = reading(1200)
        #expect(await phone.isPrivate(1))
    }

    /// A tap while the sources are read, before the check answers.
    @Test func aTapWhileTheSourcesAreReadCounts() async throws {
        let range = RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: 1, last: 1)
        let utc = TimeZone(identifier: "UTC")!
        for mark in [PrivateMarkSet(stretches: [PrivateStretch(startingAt: reading(0))]), PrivateMarkSet(recordingRanges: [range]),
                     PrivateMarkSet(dayMarks: [PrivateDayMark(day: "2026-12-24", timeZone: "UTC", shown: try #require(PrivateDayMark.interval(of: "2026-12-24", in: utc)))])] {
            let phone = Phone()
            phone.recorder.sync(1, 100, 200)
            let pending = phone.pending
            let marks = StoredPrivacyMarks(library: phone.library, transcripts: SlowSources(base: phone.recorder) { pending.hold(mark, key: "tap") },
                                           archive: phone.recorder.index, pending: pending)
            #expect(await marks.privateRecordings(among: [id(1)]) == [id(1)])
        }
    }

    /// The file fills up during a pause: the other change is refused, and Resume is saved.
    @Test func aFileFilledDuringAPauseStillTakesItsEnd() throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        let limit = AssistantLibrary.sizeLimit(AssistantLibrary.privateMarksName)
        let running = try #require(phone.marks.runningPause)
        // Exactly `size` bytes: many short marks, and a few whose device names take up the rest.
        func file(_ size: Int) throws -> [RecordingRange] {
            func ranges(_ count: Int, _ pad: Int) -> [RecordingRange] {
                (0..<count).map { i in
                    let extra = min(79, max(0, pad - i * 79))
                    return .pages(device: "d" + String(repeating: "x", count: extra), session: UInt32(10_000 + i), epoch: "e1", first: 1, last: 1)
                }
            }
            func bytes(_ ranges: [RecordingRange]) throws -> Int {
                try AssistantLibrary.encodeMarks(PrivateMarkSet(recordingRanges: ranges, stretches: [running])).count
            }
            let each = try (bytes(ranges(1010, 0)) - bytes(ranges(1000, 0))) / 10
            let count = 1000 + (size - (try bytes(ranges(1000, 0)))) / each
            let result = ranges(count, size - (try bytes(ranges(count, 0))))
            try #require(try bytes(result) == size)
            return result
        }
        func put(_ ranges: [RecordingRange]) throws {
            try AssistantLibrary.encodeMarks(PrivateMarkSet(recordingRanges: ranges, stretches: [running])).write(to: phone.file)
        }
        var all = try file(limit)
        let last = all.removeLast()
        try put(all)
        let before = try Data(contentsOf: phone.file)
        #expect(throws: AssistantLibraryError(AssistantLibrary.marksFullMessage)) { try phone.library.setPrivate(true, range: last) }
        #expect(try Data(contentsOf: phone.file) == before)
        // Turning a mark off is never refused for room.
        try phone.library.setPrivate(false, range: all[0])
        try put(all)
        phone.resume(reading(600))
        try phone.save()
        #expect(phone.problem == nil && phone.running == nil)
        #expect(phone.marks.stretches.count == 1)
        // A changed clock may use half the room, and the end still fits after it.
        try put(file(limit - 300))
        try phone.reload()
        phone.readClock(reading(-3000, uptime: 50_700))
        #expect(try phone.library.loadPrivateMarks().runningPause?.clockChanged == true)
        phone.resume(reading(-2000, uptime: 51_700))
        try phone.save()
        #expect(phone.marks.stretches == [finished(-3700, 1700, later: 0)])
    }

    /// At the last byte other changes may use, a moved clock and then the end still fit, and turning a mark off is allowed.
    @Test func theRoomKeptFitsAMovedClockAndTheEnd() throws {
        let phone = Phone()
        let start = PauseReading(date: at(0.123456), uptime: 1_234_567.891)
        phone.pause(start)
        try phone.save()
        let running = try #require(phone.marks.runningPause)
        func size(_ stretch: PrivateStretch) throws -> Int { try AssistantLibrary.encodeMarks(PrivateMarkSet(stretches: [stretch])).count }
        let moved = running.seen(at: PauseReading(date: at(-9999.123456), uptime: 1_234_600.7)).seen(at: PauseReading(date: at(1e6 + 0.1), uptime: 3.3))
        let half = AssistantLibrary.roomToEndPause / 2
        #expect(try size(moved) - size(running) <= half)
        #expect(try size(moved.ended(at: PauseReading(date: at(2e6 + 0.7), uptime: 9.9))) - size(moved) <= half)
        #expect(moved.clockChanged)
    }

    /// The write fails, as on a locked iPhone: the reading still counts, and the next chance saves it.
    @Test func aReadingThatCannotBeSavedStillCounts() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.recorder.sync(1, -2900, -2800)
        let epoch = phone.pending.epoch.value, generation = phone.pending.generation
        #expect(phone.pending.note(reading(-3000, uptime: 50_600)))
        #expect(phone.pending.epoch.value != epoch && phone.pending.generation != generation)
        phone.clock.now = reading(1200)
        #expect(await phone.isPrivate(1))
        // Saved by now: the check found the clock changed again.
        #expect(try phone.library.loadPrivateMarks().runningPause?.start == at(-3600))
        #expect(try phone.library.loadPrivateMarks().runningPause?.clockChanged == true)
        #expect(phone.running?.start == at(-3600))
        #expect(phone.pending.effective(phone.marks).pauses(covering: DateInterval(start: at(-3500), end: at(-3400))).count == 1)
    }

    /// A pause whose save failed follows the clock too, and is saved whole.
    @Test func anUnsavedPauseFollowsTheClock() throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save(failing: "Full")
        phone.readClock(reading(-3000, uptime: 50_600))
        #expect(!FileManager.default.fileExists(atPath: phone.file.path))
        #expect(phone.saveAgain())
        try phone.save()
        #expect(phone.marks.runningPause?.start == at(-3600))
    }

    /// A clock moved forward explains itself, while the pause is on, in the file and in the list.
    @Test func aForwardJumpIsExplained() throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.readClock(reading(14_580, uptime: 50_180))
        #expect(phone.running?.clockChanged == true)
        #expect(phone.running?.start == at(0))
        phone.resume(reading(14_700, uptime: 50_300))
        try phone.save()
        try phone.relaunch()
        let pause = try #require(phone.switches.finishedPauses(marks: phone.marks).first)
        #expect(pause == finished(0, 14_700, later: 14_400))
        #expect(pause.clockChanged)
        #expect(pause.duration(at: reading(20_000)) == 14_700)
    }

    /// Clock forward an hour, back, and Resume: what the Pendant may have stamped by the forward clock is covered.
    @Test func aForwardClockRestoredStillCoversItsTimes() throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.readClock(reading(4200, uptime: 50_600))
        phone.readClock(reading(1200))
        phone.resume(reading(1800))
        try phone.save()
        #expect(phone.marks.stretches == [finished(0, 5400, later: 3600)])
    }

    /// Automatic time: small corrections write nothing, say nothing and make nothing stale.
    @Test func ordinaryCorrectionsAreInvisible() async throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        let file = try Data(contentsOf: phone.file), revision = phone.library.settingsRevision
        let epoch = phone.library.privacyEpoch.value, holds = phone.pending.epoch.value
        for (seconds, off) in [(600.0, 25.0), (1200, -25), (90_000, 3)] {
            phone.readClock(reading(seconds + off, uptime: 50_000 + seconds))
            _ = await phone.privacy.unavailable()
        }
        #expect(phone.running?.start == at(0) && phone.running?.clockChanged == false)
        #expect(try Data(contentsOf: phone.file) == file)
        #expect(phone.library.settingsRevision == revision)
        #expect(phone.library.privacyEpoch.value == epoch && phone.pending.epoch.value == holds)
    }

    /// The iPhone restarted. Seen at the first launch after it, the pause goes on counting, also once it has been up longer
    /// than it had been at the tap. A right clock is never called changed.
    @Test func aRestartIsRememberedOnceSeen() async throws {
        let phone = Phone()
        phone.pause(PauseReading(date: at(0), uptime: 3600))
        try phone.save()
        try phone.relaunch()
        phone.readClock(reading(7200, uptime: 600))
        #expect(phone.running?.clockChanged == false && phone.running?.start == at(0))
        try phone.relaunch()
        phone.recorder.sync(1, 20_000, 20_100)
        // Six hours and a half after the restart, with the clock moved back six hours.
        phone.resume(reading(3600, uptime: 18_600))
        try phone.save()
        #expect(phone.marks.stretches == [finished(-21_600, 25_200, later: 0)])
        #expect(await phone.isPrivate(1))
    }

    /// The limit: a restart Keeper first sees when the iPhone has been up longer than at the tap can't be told from a clock
    /// moved forward. The times are right, and the note names both.
    @Test func aRestartSeenTooLateStillCoversTheTaps() {
        let running = PrivateStretch(startingAt: PauseReading(date: at(0), uptime: 3600))
        let ended = running.ended(at: reading(40_000, uptime: 20_000))
        #expect(ended.start == at(0) && ended.end == at(40_000) && ended.clockChanged)
        #expect(PauseWording.clockChanged.contains("clock changed") && PauseWording.clockChanged.contains("iPhone restarted"))
    }

    /// Readings from before the tap, and ones that arrive late, say nothing about a pause.
    @Test func onlyReadingsDuringThePauseCount() throws {
        let phone = Phone()
        phone.readClock(reading(-9000, uptime: 40_000))
        phone.readClock(reading(-50_000, uptime: 41_000))
        phone.pause(reading(0))
        #expect(phone.pending.readings == [reading(0)])
        #expect(!phone.pending.note(reading(-60_000, uptime: 49_999)))
        #expect(phone.running?.start == at(0) && phone.running?.clockChanged == false)
    }

    /// The file and a hold can know the same pause by different readings. Together, and when it ends, it keeps both.
    @Test func onePauseKnownByTwoReadingsKeepsBoth() throws {
        let phone = Phone()
        let raw = PrivateStretch(startingAt: reading(0))
        let back = raw.seen(at: reading(-3000, uptime: 50_600)), ahead = raw.seen(at: reading(4200, uptime: 50_600))
        for (first, second) in [(back, ahead), (ahead, back), (raw, back), (ahead, raw)] {
            var marks = PrivateMarkSet(stretches: [first])
            marks.formUnion(PrivateMarkSet(stretches: [second]))
            let joined = try #require(marks.runningPause)
            #expect(marks.stretches.count == 1)
            #expect(joined.start == min(first.start, second.start))
            #expect(joined.laterStart == [first, second].compactMap(\.laterStart).max())
        }
        try phone.library.startPause(ahead)
        try phone.library.endPause(as: finished(0, 9000))
        #expect(try phone.library.loadPrivateMarks().stretches == [finished(0, 9000, later: 3600)])
    }

    /// A reading taken once the pause has ended never brings it back.
    @Test func aLateReadingNeverRevivesAPause() throws {
        let phone = Phone()
        phone.pause(reading(0))
        try phone.save()
        phone.resume(reading(600))
        try phone.save()
        phone.readClock(reading(-3000, uptime: 51_000))
        try phone.reload()
        #expect(phone.running == nil && phone.marks.stretches == [finished(0, 600)])
    }

    /// A mark that changes during the check itself makes it start over, and one that never settles ends as Private. A sync or
    /// a transcription, which moves only the privacy epoch, does neither.
    @Test func aCheckIsMadeAgainOnlyWhenAMarkChanges() async throws {
        final class Hook: @unchecked Sendable { var calls = 0; var action: (Int) -> Void = { _ in } }
        let range = RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: 1, last: 1)
        func check(_ action: @escaping (Int, PendingPrivateMarks) -> Void) async -> (Set<String>, Int) {
            let phone = Phone(), hook = Hook(), pending = phone.pending
            // The archive's counter is read after the marks, in the same pass.
            let index = ArchivePageIndex(archiveGeneration: { hook.calls += 1; hook.action(hook.calls); return 0 })
            index.publish(ArchivePageClock(pages: []), from: index.beginScan())
            hook.calls = 0
            let marks = StoredPrivacyMarks(library: phone.library, transcripts: FixedTranscriptSources([:]), archive: index, pending: pending)
            hook.action = { action($0, pending) }
            let result = await marks.privateRecordings(among: [id(1), id(5)])
            return (result, hook.calls)
        }
        let once = await check { call, pending in if call == 1 { pending.hold(PrivateMarkSet(recordingRanges: [range]), key: "tap") } }
        #expect(once.0 == [id(1)] && once.1 == 2)
        let always = await check { call, pending in pending.hold(PrivateMarkSet(), key: "\(call)") }
        #expect(always.0 == [id(1), id(5)] && always.1 == 3)
        let sync = await check { _, pending in pending.epoch.advance() }
        #expect(sync.0.isEmpty && sync.1 == 1)
    }
}
