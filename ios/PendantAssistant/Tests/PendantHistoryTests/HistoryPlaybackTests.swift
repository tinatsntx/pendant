import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// Playing imported audio (phase 6a-3): the one verified open file the app may read, and the rows and links that lead
// to it. Synthetic Ogg bytes only. These run on Linux and macOS.

private struct PlaybackRig {
    let temp = TemporaryFolder()
    let vault: HistoryAudioVault

    init(limits: HistoryLimits = .standard) throws {
        let folder = temp.url.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        vault = HistoryAudioVault(directory: URL(fileURLWithPath: folder.resolvingSymlinksInPath().path, isDirectory: true),
                                  limits: limits)
    }

    func file(_ digest: String) -> URL { vault.directory.appendingPathComponent(digest + ".ogg") }

    /// Puts `audio` in the vault under its digest, as an import does.
    @discardableResult
    func keep(_ audio: Data) throws -> String {
        let digest = HistoryDigest.hex(audio)
        try audio.write(to: file(digest))
        return digest
    }

    /// Opens through the vault's check, as the store does.
    func open(_ audio: Data, digest: String? = nil, bytes: Int64? = nil) -> HistoryPlaybackAudio? {
        let size = bytes ?? Int64(audio.count)
        guard let descriptor = vault.openVerified(digest: digest ?? HistoryDigest.hex(audio), bytes: size) else { return nil }
        return HistoryPlaybackAudio(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 3_600),
                                    byteCount: size, descriptor: descriptor)
    }
}

private func date(_ text: String) throws -> Date {
    try #require(HistoryTime.parse(text))
}

private func clip(_ start: String, _ end: String, _ audio: Data) throws -> HistoryAudioClip {
    HistoryAudioClip(start: try date(start), end: try date(end), digest: HistoryDigest.hex(audio), bytes: Int64(audio.count),
                     fileURL: URL(fileURLWithPath: "/nonexistent/synthetic.ogg"))
}

@Suite struct HistoryPlaybackTests {
    @Test func aVerifiedFileIsReadInBoundedPieces() throws {
        let rig = try PlaybackRig()
        let audio = fakeOgg("played", size: 2_500_000)
        try rig.keep(audio)
        let opened = rig.open(audio)
        let file = try #require(opened)
        #expect(file.byteCount == Int64(audio.count))
        #expect(file.sourceLabel == ImportedHistorySource.label)
        var read = Data()
        var pieces = 0
        while pieces < 10 {
            let piece = try file.read(at: Int64(read.count), maximum: 4 << 20)
            #expect(piece.count <= HistoryPlaybackAudio.maximumRead)
            if piece.isEmpty { break }
            read.append(piece)
            pieces += 1
        }
        #expect(pieces == 3)
        #expect(read == audio)
        let tail = try file.read(at: Int64(audio.count - 10), maximum: 100)
        #expect(tail == audio.suffix(10))
        #expect(throws: HistoryPlaybackRefusal.unreadable) { try file.read(at: Int64(audio.count + 1), maximum: 10) }
        #expect(throws: HistoryPlaybackRefusal.unreadable) { try file.read(at: -1, maximum: 10) }
        #expect(throws: HistoryPlaybackRefusal.unreadable) { try file.read(at: 0, maximum: 0) }
    }

    /// A later import may remove the file from the vault; what is already open keeps playing what was checked.
    @Test func anOpenFileOutlivesItsRemovalFromTheVault() throws {
        let rig = try PlaybackRig()
        let audio = fakeOgg("removed")
        let digest = try rig.keep(audio)
        let opened = rig.open(audio)
        let file = try #require(opened)
        try FileManager.default.removeItem(at: rig.file(digest))
        #expect(try file.read(at: 0, maximum: 1 << 20) == audio)
        #expect(rig.open(audio) == nil)
    }

    @Test func onlyTheExactFileOpens() throws {
        let rig = try PlaybackRig()
        let audio = fakeOgg("exact")
        let digest = try rig.keep(audio)
        #expect(rig.open(audio) != nil)
        #expect(rig.open(audio, bytes: Int64(audio.count + 1)) == nil)
        #expect(rig.open(audio, bytes: Int64(audio.count - 1)) == nil)
        #expect(rig.open(audio, bytes: 0) == nil)
        #expect(rig.open(audio, digest: HistoryDigest.hex(Data("another window".utf8))) == nil)
        #expect(rig.open(audio, digest: "../" + digest) == nil)
        #expect(rig.open(audio, digest: "") == nil)
        // Damaged at rest: the same size with one bit changed.
        var damaged = audio
        damaged[300] ^= 0x01
        try damaged.write(to: rig.file(digest))
        #expect(rig.open(audio) == nil)
        // Bytes that match their digest but aren't Ogg.
        let notOgg = Data(repeating: 0x41, count: 600)
        try rig.keep(notOgg)
        #expect(rig.open(notOgg) == nil)
        // Larger than the history's limit.
        var limits = HistoryLimits()
        limits.maximumAudioBytes = 100
        let small = try PlaybackRig(limits: limits)
        let fine = fakeOgg("fine")
        try small.keep(fine)
        #expect(small.open(fine) == nil)
    }

    @Test func aLinkOrASecondNameIsRefused() throws {
        let rig = try PlaybackRig()
        let audio = fakeOgg("linked")
        let digest = HistoryDigest.hex(audio)
        let outside = rig.temp.url.appendingPathComponent("outside.ogg")
        try audio.write(to: outside)
        try FileManager.default.createSymbolicLink(at: rig.file(digest), withDestinationURL: outside)
        #expect(rig.open(audio) == nil)
        try FileManager.default.removeItem(at: rig.file(digest))
        try FileManager.default.linkItem(at: outside, to: rig.file(digest))
        #expect(rig.open(audio) == nil)
        try FileManager.default.removeItem(at: outside)
        #expect(rig.open(audio) != nil)
    }

    @Test func refusalsAreFixedTextWithoutPaths() {
        for refusal in [HistoryPlaybackRefusal.gone, .changed, .damaged, .unreadable] {
            #expect(!refusal.message.isEmpty)
            #expect(!refusal.message.contains("/"))
            #expect(!refusal.message.contains(".ogg"))
            #expect(refusal.localizedDescription == refusal.message)
        }
    }

    // MARK: Links and rows

    @Test func audioLinksRejectNegativeStartsLikeTheImporter() {
        let digest = HistoryDigest.hex(Data("a".utf8))
        #expect(HistoryAudioLink(startMilliseconds: -1, endMilliseconds: 1, digest: digest, bytes: 1) == nil)
        #expect(HistoryAudioLink(startMilliseconds: Int64.min, endMilliseconds: 1, digest: digest, bytes: 1) == nil)
    }

    @Test func aLinkNeedsASaneWindowAndDigest() {
        let digest = HistoryDigest.hex(Data("a".utf8))
        #expect(HistoryAudioLink(startMilliseconds: 0, endMilliseconds: 1, digest: digest, bytes: 1) != nil)
        #expect(HistoryAudioLink(startMilliseconds: 0, endMilliseconds: 7_200_000, digest: digest, bytes: 1) != nil)
        #expect(HistoryAudioLink(startMilliseconds: 0, endMilliseconds: 7_200_001, digest: digest, bytes: 1) == nil)
        #expect(HistoryAudioLink(startMilliseconds: 10, endMilliseconds: 10, digest: digest, bytes: 1) == nil)
        #expect(HistoryAudioLink(startMilliseconds: 10, endMilliseconds: 5, digest: digest, bytes: 1) == nil)
        #expect(HistoryAudioLink(startMilliseconds: 0, endMilliseconds: 1, digest: "../audio", bytes: 1) == nil)
        #expect(HistoryAudioLink(startMilliseconds: 0, endMilliseconds: 1, digest: digest, bytes: 0) == nil)
    }

    @Test func aClipsLinkKeepsItsWindowInMilliseconds() throws {
        let audio = fakeOgg("window")
        let made = HistoryAudioLink(try clip("2026-10-01T08:00:00-05:00", "2026-10-01T10:00:00-05:00", audio))
        let link = try #require(made)
        #expect(link.startMilliseconds == milliseconds("2026-10-01T08:00:00-05:00"))
        #expect(link.endMilliseconds == milliseconds("2026-10-01T10:00:00-05:00"))
        #expect(link.digest == HistoryDigest.hex(audio))
        #expect(link.bytes == Int64(audio.count))
        #expect(link.window == HistoryAudioLink.Window(start: link.startMilliseconds, end: link.endMilliseconds))
    }

    @Test func rowsAreOnePerWindowInTimeOrder() throws {
        let same = fakeOgg("same")
        let late = try clip("2026-10-05T23:00:00-05:00", "2026-10-06T01:00:00-05:00", same)
        let morning = try clip("2026-10-05T08:00:00-05:00", "2026-10-05T09:00:00-05:00", same)
        let rows = HistoryAudioRow.rows([late, morning, late], reference: try date("2026-10-05T12:00:00-05:00"),
                                        timeZone: chicago)
        // Listed twice, still one row; identical audio in two windows, still two rows.
        #expect(rows.map(\.start) == [morning.start, late.start])
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.map(\.link.digest) == [HistoryDigest.hex(same), HistoryDigest.hex(same)])
        #expect(rows.allSatisfy { $0.sourceLabel == ImportedHistorySource.label })
    }

    @Test func rowsShowDatesWhereTheTimeAloneWouldMislead() throws {
        let late = try clip("2026-10-05T23:00:00-05:00", "2026-10-06T01:00:00-05:00", fakeOgg("late"))
        let startDay = HistoryAudioRow.rows([late], reference: try date("2026-10-05T12:00:00-05:00"), timeZone: chicago)
        #expect(startDay.map(\.showsStartDate) == [false])
        #expect(startDay.map(\.showsEndDate) == [true])
        let nextDay = HistoryAudioRow.rows([late], reference: try date("2026-10-06T00:30:00-05:00"), timeZone: chicago)
        #expect(nextDay.map(\.showsStartDate) == [true])
        #expect(nextDay.map(\.showsEndDate) == [true])
        // In UTC the same window is 04:00 to 06:00 on one day.
        let inUTC = HistoryAudioRow.rows([late], reference: try date("2026-10-05T23:30:00-05:00"), timeZone: utc)
        #expect(inUTC.map(\.showsStartDate) == [false])
        #expect(inUTC.map(\.showsEndDate) == [false])
    }
}
