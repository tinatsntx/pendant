import Foundation
import PendantModels
import Testing

// Round 6 review findings on PR #28 (Codex 2, 3, 5 and 7; Gemini 1, 2 and 3), in package code.
// Synthetic data only.

private func at(_ page: UInt32, _ packet: UInt32 = 0) -> PagePosition {
    PagePosition(page: page, packet: packet)
}

private func run(_ start: PagePosition, _ end: PagePosition, session: UInt32 = 1) -> RecordingRange {
    RecordingRange(device: "dev", session: session, epoch: "e1", start: start, end: end)
}

private func pages(_ first: UInt32, _ last: UInt32, session: UInt32 = 1) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: session, epoch: "e1", first: first, last: last)
}

private func tail(from page: UInt32, session: UInt32 = 1) -> RecordingRange {
    run(at(page), at(.max, PagePosition.endOfPage), session: session)
}

private let morning = Date(timeIntervalSince1970: 1_796_083_200)

private func page(_ number: UInt32, minute: Double) -> ArchivePageClock.Page {
    ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: number,
                          span: DateInterval(start: morning.addingTimeInterval(minute * 60), duration: 60))
}

private func temporaryLibrary(epoch: PrivacyEpoch = PrivacyEpoch()) -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round6-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support, privacyEpoch: epoch), support)
}

private func source(_ range: RecordingRange) -> TranscriptSource {
    TranscriptSource(range: range, endKnown: true, span: nil, version: "v")
}

@Suite struct Round6ModelTests {
    // MARK: Codex blocker 2: turning off the last listed recording removes only its own tail.

    /// A later recording, missing from the list but with a searchable transcript, keeps its own mark
    /// when an earlier recording is turned off as if it were last; its transcript stays Private.
    @Test func aLaterRecordingMissingFromTheListKeepsItsMark() {
        let earlier = pages(13, 15)
        let laterFinite = pages(20, 22)
        let laterTail = tail(from: 30)
        // The earlier recording's own older mark runs to the end of the session from inside it.
        var marks = PrivateMarkSet(recordingRanges: [tail(from: 13), laterFinite, laterTail])
        // Kept as marks of their own, not swallowed by the earlier tail.
        #expect(marks.recordingRanges.count == 3)
        marks.unmark(earlier, endingSession: true)
        #expect(marks.recordingRanges == [laterFinite, laterTail])
        let blocked = StoredPrivacyMarks.privateRecordings(
            among: ["dev:1:e1:20:0", "dev:1:e1:30:0", "dev:1:e1:13:0"], marks: marks,
            sources: ["dev:1:e1:20:0": source(pages(20, 21)), "dev:1:e1:30:0": source(pages(30, 31)),
                      "dev:1:e1:13:0": source(earlier)],
            clock: nil)
        #expect(blocked == ["dev:1:e1:20:0", "dev:1:e1:30:0"])
    }

    /// Never a tail that starts before the recording, and never one that starts after it.
    @Test func onlyATailStartingInsideTheRecordingGoes() {
        let recording = run(at(13, 40), at(15, 10))
        var before = PrivateMarkSet(recordingRanges: [tail(from: 12)])
        before.unmark(recording, endingSession: true)
        #expect(before.recordingRanges == [run(at(12), at(13, 40)), run(at(15, 10), at(.max, PagePosition.endOfPage))])
        var after = PrivateMarkSet(recordingRanges: [run(at(15, 10), at(.max, PagePosition.endOfPage))])
        after.unmark(recording, endingSession: true)
        #expect(after.recordingRanges == [run(at(15, 10), at(.max, PagePosition.endOfPage))])
        var inside = PrivateMarkSet(recordingRanges: [run(at(14, 3), at(.max, PagePosition.endOfPage))])
        inside.unmark(recording, endingSession: true)
        #expect(inside.recordingRanges.isEmpty)
        // Not ending the session: only the recording's own audio goes.
        var notLast = PrivateMarkSet(recordingRanges: [run(at(14, 3), at(.max, PagePosition.endOfPage))])
        notLast.unmark(recording)
        #expect(notLast.recordingRanges == [run(at(15, 10), at(.max, PagePosition.endOfPage))])
    }

    // MARK: Gemini 1: "last listed" fails closed.

    @Test func theLastListedCheckFailsClosed() {
        let r1 = pages(10, 12), r2 = pages(13, 15)
        // No accepted scan yet (as after a rejected scan): never last.
        #expect(!SessionListing.isLast(r1, listed: nil, issues: []))
        // An empty list, or a list without the recording: never last.
        #expect(!SessionListing.isLast(r1, listed: [], issues: []))
        #expect(!SessionListing.isLast(r1, listed: [r2], issues: []))
        // A later recording of its session is listed.
        #expect(!SessionListing.isLast(r1, listed: [r1, r2], issues: []))
        // A page after it in its session had a problem: a later recording may hide there.
        #expect(!SessionListing.isLast(r2, listed: [r1, r2], issues: [pages(18, 18)]))
        // Problems elsewhere, or before it, do not matter.
        #expect(SessionListing.isLast(r2, listed: [r1, r2], issues: [pages(11, 11), pages(40, 41, session: 2)]))
        #expect(SessionListing.isLast(r2, listed: [r1, r2, pages(1, 2, session: 2)], issues: []))
    }

    // MARK: Codex major 3 and Gemini 3: contradictory provenance is untrusted.

    @Test func contradictoryProvenanceIsUntrustedAndNeverLeaves() async throws {
        let id = "dev:1:e1:10:0"
        func audio(session: UInt32 = 1, lastPage: UInt32, endPacket: UInt32?) -> TranscriptSource.SavedAudio {
            TranscriptSource.SavedAudio(device: "dev", session: session, epoch: "e1", firstPage: 10, firstPacket: 0,
                                        lastPage: lastPage, endPacket: endPacket)
        }
        func checked(_ saved: TranscriptSource.SavedAudio?, _ revision: String?) -> TranscriptSource? {
            TranscriptSource.checked(recordingID: id, audio: saved, revision: revision, span: nil, version: "v")
        }
        // Another session than the ID's.
        #expect(checked(audio(session: 2, lastPage: 12, endPacket: nil), nil)?.untrusted == true)
        // A zero end packet on a later last page would drop that page.
        #expect(checked(audio(lastPage: 12, endPacket: 0), nil)?.untrusted == true)
        #expect(checked(audio(lastPage: 10, endPacket: 0), nil)?.untrusted == true)
        // A revision that does not add up, or disagrees with the saved audio.
        #expect(checked(nil, "10:12:4")?.untrusted == true)
        #expect(checked(audio(lastPage: 12, endPacket: nil), "10:13:4")?.untrusted == true)
        // Sound provenance is trusted, and a transcript with none is known by its start only.
        let sound = try #require(checked(audio(lastPage: 12, endPacket: 30), "10:12:3"))
        #expect(!sound.untrusted && sound.endKnown && sound.range.lastPage == 12)
        let legacy = try #require(checked(nil, nil))
        #expect(!legacy.untrusted && !legacy.endKnown)

        // Untrusted never leaves, marks or none; the same transcript with sound provenance may.
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        let untrusted = try #require(checked(audio(session: 2, lastPage: 12, endPacket: nil), nil))
        #expect(await marks.privateRecordings(among: [id], snapshots: [id: untrusted]) == [id])
        #expect(await marks.privateRecordings(among: [id], snapshots: [id: sound]).isEmpty)
        let lookedUp = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: untrusted]), archive: ArchivePageIndex())
        #expect(await lookedUp.privateRecordings(among: [id]) == [id])
        // With a mark in another session that the ID's session alone would miss.
        try library.setPrivate(true, range: pages(10, 12, session: 2))
        #expect(await marks.privateRecordings(among: [id], snapshots: [id: untrusted]) == [id])
    }

    // MARK: Codex major 7: one unreadable page refuses only what touches it.

    @Test func anUnreadablePageRefusesOnlyTheTranscriptsThatTouchIt() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2027-01-05", timeZone: TimeZone(identifier: "UTC")!)
        let index = ArchivePageIndex()
        let clock = ArchivePageClock(pages: [page(10, minute: 0), page(11, minute: 1), page(20, minute: 10), page(21, minute: 11)],
                                     unreadable: [pages(12, 12)])
        // An unlocked, complete scan with an unreadable page is accepted.
        #expect(index.finish(index.beginScan(), clock: clock, unlockedThroughout: true) == .accepted)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: index)
        #expect(await marks.unavailable() == nil)
        let clear = "dev:1:e1:20:0", touching = "dev:1:e1:10:0"
        let judged = await marks.privateRecordings(among: [clear, touching],
                                                   snapshots: [clear: source(pages(20, 21)), touching: source(pages(10, 12))])
        #expect(judged == [touching])
        #expect(clock.touchesUnreadable(pages(12, 14)) && !clock.touchesUnreadable(pages(13, 14)))
    }

    /// A scan that started or ended locked, or spanned a lock, or did not finish, is rejected and the
    /// index is not current: every export is refused while a day is marked.
    @Test func aLockedOrUnfinishedScanIsRejected() {
        let index = ArchivePageIndex()
        let clock = ArchivePageClock(pages: [page(10, minute: 0)])
        #expect(index.finish(index.beginScan(), clock: clock, unlockedThroughout: true) == .accepted)
        #expect(index.current != nil)
        #expect(index.finish(index.beginScan(), clock: clock, unlockedThroughout: false) == .rejected)
        #expect(index.current == nil)
        #expect(index.finish(index.beginScan(), clock: nil, unlockedThroughout: true) == .rejected)
        #expect(index.current == nil)
        // An older scan never overrides a newer accepted one; it is superseded, not an error.
        let older = index.beginScan()
        #expect(index.finish(index.beginScan(), clock: clock, unlockedThroughout: true) == .accepted)
        #expect(index.finish(older, clock: clock, unlockedThroughout: true) == .superseded)
        #expect(index.current != nil)
    }

    // MARK: Codex 1 and 5, Gemini 2: one privacy epoch, moved at each authoritative write.

    @Test func everyPrivacyWriteMovesTheEpoch() throws {
        let epoch = PrivacyEpoch()
        let (library, support) = temporaryLibrary(epoch: epoch)
        defer { try? FileManager.default.removeItem(at: support) }
        func moves(_ change: () throws -> Void) rethrows -> Bool {
            let before = epoch.value
            try change()
            return epoch.value != before
        }
        // The marks file.
        #expect(try moves { try library.setPrivate(true, range: pages(10, 12)) })
        #expect(try moves { try library.setPrivate(true, day: "2027-01-05", timeZone: TimeZone(identifier: "UTC")!) })
        // Holds added and removed.
        let pending = PendingPrivateMarks(epoch: epoch)
        #expect(moves { pending.hold(PrivateMarkSet(recordingRanges: [pages(30, 31)]), key: "a") })
        #expect(moves { pending.subtract(pages(30, 30)) })
        #expect(moves { pending.release(key: "a") })
        #expect(!moves { pending.release(key: "a") })
        // The accepted scan: published, failed (which clears the current one), and a reported change.
        let index = ArchivePageIndex(epoch: epoch)
        let clock = ArchivePageClock(pages: [page(10, minute: 0)])
        #expect(moves { _ = index.finish(index.beginScan(), clock: clock, unlockedThroughout: true) })
        // The same clock again, still current: nothing a payload depends on changed.
        #expect(!moves { _ = index.finish(index.beginScan(), clock: clock, unlockedThroughout: true) })
        #expect(moves { index.scanFailed(index.beginScan()) })
        #expect(index.current == nil)
        #expect(moves { index.archiveDidChange() })
    }
}
