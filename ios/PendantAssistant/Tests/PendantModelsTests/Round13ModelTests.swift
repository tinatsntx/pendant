import Foundation
import PendantModels
import Testing

// Round 13 review of PR #28 (Codex finding 1): a transcript whose saved provenance is there but cannot be
// read still reads, as on `main`, but nothing it would have said can be relied on, so it never leaves.
// Round 14 (finding 3): the same for a saved transcript that names another recording than the one it
// was read under; Keeper passes `untrusted` for both (`KeeperTranscriptSources.source`).
// Synthetic data only.

@Test func unreadableProvenanceIsUntrustedAndNeverLeaves() async throws {
    let id = "dev:1:e1:10:0"
    let audio = TranscriptSource.SavedAudio(device: "dev", session: 1, epoch: "e1", firstPage: 10, firstPacket: 0,
                                            lastPage: 12, endPacket: 30)
    let sound = try #require(TranscriptSource.checked(recordingID: id, audio: audio, revision: "10:12:3", span: nil, version: "v"))
    #expect(!sound.untrusted)
    // The same provenance, or none, with a field that could not be read: untrusted either way.
    for saved: TranscriptSource.SavedAudio? in [audio, nil] {
        let unreadable = try #require(TranscriptSource.checked(recordingID: id, audio: saved, revision: "10:12:3", span: nil,
                                                               version: "v", untrusted: true))
        #expect(unreadable.untrusted && !unreadable.endKnown)
    }
    let unreadable = try #require(TranscriptSource.checked(recordingID: id, audio: nil, revision: nil, span: nil,
                                                           version: "v", untrusted: true))

    // Private with no marks at all, judged from a snapshot or looked up; the sound one may leave.
    let support = FileManager.default.temporaryDirectory.appending(path: "round13-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch())
    let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
    #expect(await marks.privateRecordings(among: [id], snapshots: [id: unreadable]) == [id])
    #expect(await marks.privateRecordings(among: [id], snapshots: [id: sound]).isEmpty)
    let lookedUp = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: unreadable]),
                                      archive: ArchivePageIndex())
    #expect(await lookedUp.privateRecordings(among: [id]) == [id])
}
