#if canImport(SQLite3)
import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// The history store opening imported audio for playback (phase 6a-3), and the days its audio covers, on synthetic
// exports. macOS only (SQLite3), as for the other store tests.

private struct PlaybackStoreRig {
    let temp = TemporaryFolder()
    let store: LimitlessHistoryStore

    init() {
        store = LimitlessHistoryStore(support: temp.url.appendingPathComponent("Support", isDirectory: true), includeInBackup: false)
    }
}

private func time(_ text: String) throws -> Date {
    try #require(HistoryTime.parse(text))
}

@Suite struct HistoryPlaybackStoreTests {
    @Test func aWindowOpensOnlyWithTheAudioItWasListedWith() async throws {
        let rig = PlaybackStoreRig()
        let export = try standardExport(in: rig.temp)
        let report = try await rig.store.importFolder(at: export.root)
        try #require(report.clipsAdded == 1)
        let clips = try await rig.store.clips(overlapping: DateInterval(start: try time("2026-10-01T08:30:00-05:00"), duration: 60))
        let clip = try #require(clips.first)
        let made = HistoryAudioLink(clip)
        let link = try #require(made)

        let audio = try await rig.store.playbackAudio(for: link)
        #expect(audio.byteCount == Int64(fakeOgg("one").count))
        #expect(audio.start == clip.start)
        #expect(audio.end == clip.end)
        #expect(audio.sourceLabel == ImportedHistorySource.label)
        #expect(try audio.read(at: 0, maximum: 1 << 20) == fakeOgg("one"))

        let otherWindow = HistoryAudioLink(startMilliseconds: link.startMilliseconds + 1, endMilliseconds: link.endMilliseconds,
                                           digest: link.digest, bytes: link.bytes)
        let gone = try #require(otherWindow)
        await #expect(throws: HistoryPlaybackRefusal.gone) { _ = try await rig.store.playbackAudio(for: gone) }

        let otherAudio = HistoryAudioLink(startMilliseconds: link.startMilliseconds, endMilliseconds: link.endMilliseconds,
                                          digest: HistoryDigest.hex(fakeOgg("two")), bytes: link.bytes)
        let changed = try #require(otherAudio)
        await #expect(throws: HistoryPlaybackRefusal.changed) { _ = try await rig.store.playbackAudio(for: changed) }

        let otherSize = HistoryAudioLink(startMilliseconds: link.startMilliseconds, endMilliseconds: link.endMilliseconds,
                                         digest: link.digest, bytes: link.bytes + 1)
        let resized = try #require(otherSize)
        await #expect(throws: HistoryPlaybackRefusal.changed) { _ = try await rig.store.playbackAudio(for: resized) }
    }

    @Test func damagedOrMissingAudioIsRefused() async throws {
        let rig = PlaybackStoreRig()
        let export = try standardExport(in: rig.temp)
        _ = try await rig.store.importFolder(at: export.root)
        let clips = try await rig.store.clips(overlapping: DateInterval(start: try time("2026-10-01T08:30:00-05:00"), duration: 60))
        let clip = try #require(clips.first)
        let made = HistoryAudioLink(clip)
        let link = try #require(made)

        var damaged = fakeOgg("one")
        damaged[300] ^= 0x01
        try damaged.write(to: clip.fileURL)
        await #expect(throws: HistoryPlaybackRefusal.damaged) { _ = try await rig.store.playbackAudio(for: link) }

        let outside = rig.temp.url.appendingPathComponent("outside.ogg")
        try fakeOgg("one").write(to: outside)
        try FileManager.default.removeItem(at: clip.fileURL)
        try FileManager.default.createSymbolicLink(at: clip.fileURL, withDestinationURL: outside)
        await #expect(throws: HistoryPlaybackRefusal.damaged) { _ = try await rig.store.playbackAudio(for: link) }

        try FileManager.default.removeItem(at: clip.fileURL)
        await #expect(throws: HistoryPlaybackRefusal.damaged) { _ = try await rig.store.playbackAudio(for: link) }

        // Importing again repairs the copy, and the same link plays.
        _ = try await rig.store.importFolder(at: export.root)
        let repaired = try await rig.store.playbackAudio(for: link)
        #expect(try repaired.read(at: 0, maximum: 1 << 20) == fakeOgg("one"))
    }

    @Test func audioDaysRequireAListedClip() async throws {
        let rig = PlaybackStoreRig()
        let export = try standardExport(in: rig.temp)
        try export.savedWindow("2026-10-05", startMs: milliseconds("2026-10-05T23:00:00-05:00"),
                               endMs: milliseconds("2026-10-06T01:00:00-05:00"), file: "2300-0100.ogg", audio: fakeOgg("late"))
        _ = try await rig.store.importFolder(at: export.root)
        let day = try #require(HistoryTime.interval(ofDay: "2026-10-05", in: chicago))
        let clips = try await rig.store.clips(overlapping: day)
        let clip = try #require(clips.first)
        let before = try await rig.store.audioDayNames(timeZone: chicago)
        #expect(before == ["2026-10-01", "2026-10-05", "2026-10-06"])
        try Data([0]).write(to: clip.fileURL)
        #expect(try await rig.store.clips(overlapping: day).isEmpty)
        let damaged = try await rig.store.audioDayNames(timeZone: chicago)
        #expect(damaged == ["2026-10-01"])
        try FileManager.default.removeItem(at: clip.fileURL)
        let missing = try await rig.store.audioDayNames(timeZone: chicago)
        #expect(missing == ["2026-10-01"])
        _ = try await rig.store.importFolder(at: export.root)
        let repaired = try await rig.store.audioDayNames(timeZone: chicago)
        #expect(repaired == before)
    }

    @Test func audioOnlyDaysAndWindowsAcrossMidnightAreListed() async throws {
        let rig = PlaybackStoreRig()
        let export = try standardExport(in: rig.temp)
        let same = fakeOgg("same")
        try export.savedWindow("2026-10-05", startMs: milliseconds("2026-10-05T08:00:00-05:00"),
                               endMs: milliseconds("2026-10-05T09:00:00-05:00"), file: "0800-0900.ogg", audio: same)
        try export.savedWindow("2026-10-05", startMs: milliseconds("2026-10-05T23:00:00-05:00"),
                               endMs: milliseconds("2026-10-06T01:00:00-05:00"), file: "2300-0100.ogg", audio: same)
        try export.savedWindow("2026-10-07", startMs: milliseconds("2026-10-07T22:00:00-05:00"),
                               endMs: milliseconds("2026-10-08T00:00:00-05:00"), file: "2200-0000.ogg", audio: fakeOgg("midnight"))
        let report = try await rig.store.importFolder(at: export.root)
        #expect(report.clipsAdded == 4)

        // A window ending exactly at midnight is not on the next day; one crossing it is on both.
        let local = try await rig.store.audioDayNames(timeZone: chicago)
        #expect(local == ["2026-10-01", "2026-10-05", "2026-10-06", "2026-10-07"])
        let inUTC = try await rig.store.audioDayNames(timeZone: utc)
        #expect(inUTC == ["2026-10-01", "2026-10-05", "2026-10-06", "2026-10-08"])
        let entryDays = try await rig.store.dayNames(timeZone: chicago)
        #expect(entryDays == ["2026-10-01", "2026-10-02", "2026-10-03"])
        let overview = try await rig.store.historyDayNames(timeZone: chicago)
        #expect(overview == HistoryDays.newestFirst(entryDays + local))
        #expect(HistoryDays.newestFirst(entryDays + local)
                == ["2026-10-07", "2026-10-06", "2026-10-05", "2026-10-03", "2026-10-02", "2026-10-01"])

        // Both windows with identical audio are listed and open on their own; the late one is on both of its days.
        let day5 = try #require(HistoryTime.interval(ofDay: "2026-10-05", in: chicago))
        let fifth = HistoryAudioRow.rows(try await rig.store.clips(overlapping: day5), reference: day5.start, timeZone: chicago)
        #expect(fifth.count == 2)
        #expect(fifth.map(\.showsEndDate) == [false, true])
        let day6 = try #require(HistoryTime.interval(ofDay: "2026-10-06", in: chicago))
        let sixth = HistoryAudioRow.rows(try await rig.store.clips(overlapping: day6), reference: day6.start, timeZone: chicago)
        #expect(sixth.map(\.link) == [fifth[1].link])
        #expect(sixth.map(\.showsStartDate) == [true])
        let day8 = try #require(HistoryTime.interval(ofDay: "2026-10-08", in: chicago))
        #expect(try await rig.store.clips(overlapping: day8).isEmpty)
        for row in fifth {
            let audio = try await rig.store.playbackAudio(for: row.link)
            #expect(try audio.read(at: 0, maximum: 1 << 20) == same)
        }
    }
}
#endif
