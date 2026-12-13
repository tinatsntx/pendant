import Foundation
import PendantModels
import PendantTranscripts
import Testing

/// #32. The store must read old words without treating a revision as proof of the audio used.
@Suite struct ExportCoverageTests {
    private let id = "dev:1:e1:10:0"
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func recording(last: UInt32) -> TranscriptionRecording {
        TranscriptionRecording(id: id, start: start, duration: 1, firstPage: 10, lastPage: last,
                               pageCount: Int(last) - 9)
    }

    private func withheld(_ snapshot: TranscriptSnapshot, marks: PrivateMarkSet) throws -> Bool {
        let transcript = snapshot.transcript
        let source = try #require(TranscriptSource.checked(recordingID: id, audio: nil,
            revision: transcript.sourceRevision?.revision, span: transcript.coveredSpan,
            version: snapshot.version, untrusted: !transcript.hasVerifiedCoverage(for: id)))
        return StoredPrivacyMarks.privateRecordings(among: [id], marks: marks, sources: [id: source],
                                                     clock: nil).contains(id)
    }

    private var laterPages: PrivateMarkSet {
        PrivateMarkSet(recordingRanges: [.pages(device: "dev", session: 1, epoch: "e1", first: 11, last: 12)])
    }

    @Test(arguments: [true, false])
    func oldWordsStayLocalEvenAfterARebuildOrResave(withAudio: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try TranscriptStore(directory: root, timeZone: .gmt)
        let file = recordFile(root, id)
        let audio = withAudio ? #","sourceAudio":{"device":"dev","session":1,"epoch":"e1","firstPage":10,"firstPacket":0,"lastPage":12,"endPacket":1}"# : ""
        let json = """
        {"recordingID":"\(id)","recordingStart":0,"engine":"speechRecognizer","localeIdentifier":"en-US",
         "segments":[{"startOffset":0,"endOffset":1,"text":"SYNTHETIC"}],
         "sourceRevision":{"start":0,"duration":1,"revision":"10:10:1"}\(audio)}
        """
        try Data(json.utf8).write(to: file)
        let read = try await store.snapshot(for: id)
        let original = try #require(read)
        #expect(original.transcript.segments.first?.text == "SYNTHETIC")
        #expect(try withheld(original, marks: laterPages))
        #expect(try withheld(original, marks: PrivateMarkSet()))
        try await store.rebuild()
        let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
        let pending = try await queue.pending(in: [recording(last: 10)])
        #expect(pending.isEmpty)
        try await store.save(original.transcript)
        let saved = try await store.snapshot(for: id)
        let reread = try #require(saved)
        #expect(try withheld(reread, marks: PrivateMarkSet()))
    }

    @Test(arguments: [UInt32(10), UInt32(12)])
    func actualPagesSurviveAutomaticRecognitionAndRelaunch(last: UInt32) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try TranscriptStore(directory: root, timeZone: .gmt)
        let queue = AutoTranscriptionQueue(store: store, transcriber: EchoSpeech()) { nil }
        try await queue.run([recording(last: last)], deadline: .now + 30) { _ in
            URL(fileURLWithPath: "/synthetic.wav")
        }
        let reopened = try TranscriptStore(directory: root, timeZone: .gmt)
        let read = try await reopened.snapshot(for: id)
        let snapshot = try #require(read)
        #expect(snapshot.transcript.hasVerifiedCoverage(for: id))
        #expect(!snapshot.transcript.hasVerifiedCoverage(for: "dev:1:e1:10:1"))
        #expect(try withheld(snapshot, marks: laterPages) == (last == 12))
        #expect(try !withheld(snapshot, marks: PrivateMarkSet()))
    }

    @Test func aShorterRevisionCannotOverrideTheSavedEnd() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try TranscriptStore(directory: root, timeZone: .gmt)
        let transcript = faultWords(id, "SYNTHETIC", at: start)
        let saved = try await store.save(transcript, sourceRevision: recording(last: 12).source, wallClockAt: nil)
        #expect(saved.hasVerifiedCoverage(for: id))
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        let shorter = json.replacingOccurrences(of: "10:12:3", with: "10:10:1")
        #expect(shorter != json)
        let damaged = try JSONDecoder().decode(Transcript.self, from: Data(shorter.utf8))
        #expect(!damaged.hasVerifiedCoverage(for: id))
    }
}
