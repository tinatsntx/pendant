import Foundation
import Testing
@testable import PendantHistory

// Audio verification on synthetic Ogg bytes. These run on Linux and macOS.

private struct VaultRig {
    let temp = TemporaryFolder()
    let export: ExportFixture
    let vault: HistoryAudioVault
    let day = "2026-10-01"
    let start = milliseconds("2026-10-01T08:00:00-05:00")
    var end: Int64 { start + 7_200_000 }

    init() throws {
        export = ExportFixture(in: temp)
        let audio = temp.url.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        vault = HistoryAudioVault(directory: URL(fileURLWithPath: audio.resolvingSymlinksInPath().path, isDirectory: true), limits: .standard)
    }

    func folder() throws -> LimitlessExportFolder { try LimitlessExportFolder(root: export.root) }

    func window(_ candidates: [(String, Data, String?)]) -> HistoryAudioWindow {
        HistoryAudioWindow(startMilliseconds: start, endMilliseconds: end, candidates: candidates.map {
            HistoryAudioWindow.Candidate(fileName: $0.0, bytes: Int64($0.1.count), digest: $0.2 ?? HistoryDigest.hex($0.1))
        })
    }

    func vaultNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: vault.directory.path).sorted()
    }
}

@Suite struct HistoryAudioVaultTests {
    @Test func aVerifiedFileIsCopiedOnceUnderItsDigest() throws {
        let rig = try VaultRig()
        let audio = fakeOgg("kept", size: 3_000_000)
        try rig.export.write(audio, kind: "audio", day: rig.day, name: "0800-1000.ogg")
        let window = rig.window([("0800-1000.ogg", audio, nil)])
        let digest = HistoryDigest.hex(audio)
        #expect(try rig.vault.store(window, day: rig.day, from: rig.folder()) == .stored(digest: digest, bytes: Int64(audio.count)))
        #expect(try rig.vaultNames() == [digest + ".ogg"])
        let url = try #require(rig.vault.fileURL(digest: digest, bytes: Int64(audio.count)))
        #expect(try Data(contentsOf: url) == audio)
        #expect(rig.vault.verify(digest: digest, bytes: Int64(audio.count)))
        // Again: already there, checked again, not copied.
        #expect(try rig.vault.store(window, day: rig.day, from: rig.folder()) == .present(digest: digest, bytes: Int64(audio.count)))
        #expect(try rig.vaultNames() == [digest + ".ogg"])
    }

    @Test func everyIntegrityFailureLeavesNothingBehind() throws {
        let rig = try VaultRig()
        let audio = fakeOgg("checked")
        try rig.export.write(audio, kind: "audio", day: rig.day, name: "0800-1000.ogg")
        func failure(_ window: HistoryAudioWindow) throws -> HistoryProblem.Kind? {
            do {
                _ = try rig.vault.store(window, day: rig.day, from: rig.folder())
                return nil
            } catch let failure as HistoryAudioVault.Failure {
                return failure.kind
            }
        }
        let wrongDigest = HistoryDigest.hex(Data("something else".utf8))
        #expect(try failure(rig.window([("0800-1000.ogg", audio, wrongDigest)])) == .audioHashMismatch)
        let longer = HistoryAudioWindow(startMilliseconds: rig.start, endMilliseconds: rig.end, candidates: [
            .init(fileName: "0800-1000.ogg", bytes: Int64(audio.count + 1), digest: HistoryDigest.hex(audio))])
        #expect(try failure(longer) == .audioSizeMismatch)
        #expect(try failure(rig.window([("1000-1200.ogg", audio, nil)])) == .audioMissing)
        let notOgg = Data(repeating: 0x41, count: 600)
        try rig.export.write(notOgg, kind: "audio", day: rig.day, name: "1200-1400.ogg")
        #expect(try failure(rig.window([("1200-1400.ogg", notOgg, nil)])) == .audioNotOgg)
        var limits = HistoryLimits()
        limits.maximumAudioBytes = 100
        let small = HistoryAudioVault(directory: rig.vault.directory, limits: limits)
        let folder = try rig.folder()
        do throws(HistoryAudioVault.Failure) {
            _ = try small.store(rig.window([("0800-1000.ogg", audio, nil)]), day: rig.day, from: folder)
            Issue.record("An oversized file was stored")
        } catch {
            #expect(error.kind == .windowRecordInvalid)
        }
        #expect(try rig.vaultNames().isEmpty)
    }

    /// The newest record's file is damaged; the older record's file verifies and is used.
    @Test func aDamagedRecheckFallsBackToTheOlderVerifiedFile() throws {
        let rig = try VaultRig()
        let older = fakeOgg("older"), newer = fakeOgg("newer")
        try rig.export.write(older, kind: "audio", day: rig.day, name: "0800-1000.ogg")
        var damaged = newer
        damaged[100] ^= 0xFF
        try rig.export.write(damaged, kind: "audio", day: rig.day, name: "0800-1000.recheck-1790900000.ogg")
        let window = rig.window([("0800-1000.recheck-1790900000.ogg", newer, nil), ("0800-1000.ogg", older, nil)])
        #expect(try rig.vault.store(window, day: rig.day, from: rig.folder())
                == .stored(digest: HistoryDigest.hex(older), bytes: Int64(older.count)))
    }

    /// A file in the vault damaged at rest is not trusted: it is replaced by a verified copy.
    @Test func aDamagedStoredFileIsReplaced() throws {
        let rig = try VaultRig()
        let audio = fakeOgg("rest")
        try rig.export.write(audio, kind: "audio", day: rig.day, name: "0800-1000.ogg")
        let digest = HistoryDigest.hex(audio)
        let window = rig.window([("0800-1000.ogg", audio, nil)])
        _ = try rig.vault.store(window, day: rig.day, from: rig.folder())
        var damaged = audio
        damaged[200] ^= 0x01
        try damaged.write(to: rig.vault.directory.appendingPathComponent(digest + ".ogg"))
        #expect(!rig.vault.verify(digest: digest, bytes: Int64(audio.count)))
        #expect(try rig.vault.store(window, day: rig.day, from: rig.folder()) == .stored(digest: digest, bytes: Int64(audio.count)))
        #expect(rig.vault.verify(digest: digest, bytes: Int64(audio.count)))
    }

    @Test func pruningKeepsOnlyReferencedAudio() throws {
        let rig = try VaultRig()
        let kept = fakeOgg("kept"), dropped = fakeOgg("dropped")
        for (name, audio) in [("0800-1000.ogg", kept), ("1000-1200.ogg", dropped)] {
            try rig.export.write(audio, kind: "audio", day: rig.day, name: name)
            _ = try rig.vault.store(rig.window([(name, audio, nil)]), day: rig.day, from: rig.folder())
        }
        try Data("left by a stopped copy".utf8).write(to: rig.vault.directory.appendingPathComponent(".partial-synthetic"))
        rig.vault.prune(keeping: [HistoryDigest.hex(kept)])
        #expect(try rig.vaultNames() == [HistoryDigest.hex(kept) + ".ogg"])
    }

    @Test func aLinkInTheVaultIsNotAFile() throws {
        let rig = try VaultRig()
        let audio = fakeOgg("linked")
        let digest = HistoryDigest.hex(audio)
        let outside = rig.temp.url.appendingPathComponent("outside.ogg")
        try audio.write(to: outside)
        try FileManager.default.createSymbolicLink(at: rig.vault.directory.appendingPathComponent(digest + ".ogg"), withDestinationURL: outside)
        #expect(rig.vault.fileURL(digest: digest, bytes: Int64(audio.count)) == nil)
        #expect(!rig.vault.verify(digest: digest, bytes: Int64(audio.count)))
        #expect(rig.vault.fileURL(digest: "../outside", bytes: Int64(audio.count)) == nil)
    }
}
