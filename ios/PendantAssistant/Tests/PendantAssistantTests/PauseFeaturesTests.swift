import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// A pause (PrivatePause.swift), with no day or recording marked, must hold back a recording in every feature that reads
// transcripts, through Keeper's own stored marks. Cards are in PendantTranscripts (`aPauseRemovesItsCards`). Synthetic data only.

private struct IndexSources: TranscriptSourceReader {
    let index: AskIndex
    func sources(of ids: Set<String>) async -> [String: TranscriptSource] { index.sources(of: ids) }
}

/// Two recordings at noon, ten minutes each, on consecutive days, with a pause over part of the second.
private struct PausedWorld {
    let support = FileManager.default.temporaryDirectory.appending(path: "pause-features-\(UUID().uuidString)", directoryHint: .isDirectory)
    let index = AskIndex()
    let library: AssistantLibrary
    let marks: StoredPrivacyMarks
    let open = askID(10), paused = askID(20)

    init(running: Bool = false) throws {
        library = AssistantLibrary(support: support)
        index.add(open, day: "2026-11-28", ["The lantern budget is ninety."])
        index.add(paused, day: "2026-11-29", ["SECRET-PAUSED the lantern budget is a hundred."])
        let archive = ArchivePageIndex()
        archive.publish(ArchivePageClock(pages: [(UInt32(10), "2026-11-28"), (20, "2026-11-29")].map { page, day in
            ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: page, span: DateInterval(start: askNoon(day), duration: 600))
        }), from: archive.beginScan())
        marks = StoredPrivacyMarks(library: library, transcripts: IndexSources(index: index), archive: archive)
        let start = askNoon("2026-11-29").addingTimeInterval(500)
        if running {
            try library.startPause(PrivateStretch(startingAt: PauseReading(date: start, uptime: 100)))
        } else {
            try library.endPause(as: PrivateStretch(start: start, end: start.addingTimeInterval(1800)))
        }
    }

    func remove() { try? FileManager.default.removeItem(at: support) }

    func source(_ id: String) async throws -> TodoSource {
        let passage = try #require(try await index.passages(ofRecording: id, ordinals: 0...0).passages.first)
        return TodoSource(recordingID: id, ordinal: 0, startOffset: passage.startOffset, endOffset: passage.endOffset, date: passage.date,
                          quote: "lantern budget", passageHash: passage.hash, recordingRevision: passage.sourceRevision,
                          sourceVersion: passage.version)
    }
}

@Suite struct PauseFeaturesTests {
    @Test(arguments: [false, true]) func askLeavesOutAPausedRecording(_ running: Bool) async throws {
        let world = try PausedWorld(running: running)
        defer { world.remove() }
        let probes = AskProbes()
        let now = askNoon("2026-11-30")
        let engine = AskEngine(retriever: PassageRetriever(index: world.index, marks: world.marks, now: { now }),
                               model: OnDeviceAskModel(router: try askRouter(apple: [.text(#"Ninety [1 "budget is ninety"]."#), .finish], probes: probes)),
                               history: MemoryAskStore(), now: { now })
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.sources == [world.open])
        #expect(!probes.apple.requests.isEmpty)
        #expect(!sentText(probes.apple.requests.first).contains("SECRET-PAUSED"))
    }

    @Test func todosAndRecapsShowOnlyTheTimeOfAPausedRecording() async throws {
        let world = try PausedWorld()
        defer { world.remove() }
        let sources = [try await world.source(world.open), try await world.source(world.paused)]
        let todos = TodoBook(store: MemoryTodoStore(), index: world.index, marks: world.marks, timeZone: todoZone)
        #expect(await todos.sources(of: todoItem("t", .accepted, sources: sources)).map(\.content) == [.quote("lantern budget"), .timeOnly])

        let date = recapDate("2026-11-30 07:00")
        var entry = RecapEntry(id: "e", scheduleID: "s", occurrence: "2026-11-30", kind: .recap, title: "Recap", prompt: "",
                               coveredDay: "2026-11-29", due: date, created: date, updated: date, trigger: .wake, state: .ready,
                               writer: "apple/system#recap-1", fingerprint: "fp",
                               body: RecapBody(items: sources.map { RecapItem(section: .summary, text: "Lantern budget", sources: [$0]) }))
        entry.body.provenance = [world.open: AskSourceProvenance(revision: "10:10:1", version: "v1", span: nil),
                                 world.paused: AskSourceProvenance(revision: "20:20:1", version: "v1", span: nil)]
        let shown = await RecapBook(store: MemoryRecapStore(), index: world.index, marks: world.marks, calendar: recapCalendar()).listing(entry)
        #expect(shown.items.map(\.text) == ["Lantern budget", nil])
        #expect(shown.heldBack)
    }

    /// Hand-offs, Shortcuts and a meeting all pass this check with the snapshot they read.
    @Test func theSharedSourceCheckLeavesOutAPausedRecording() async throws {
        let world = try PausedWorld()
        defer { world.remove() }
        let items = [world.open, world.paused].map { SourcedItem(sources: [$0], value: $0) }
        let checked = await SourceCheck.filter(items, marks: world.marks, snapshots: world.index.sources(of: [world.open, world.paused]))
        #expect(checked.allowed.map(\.value) == [world.open])
        #expect(checked.privateRecordings == [world.paused])
    }

    /// Imported Limitless history touching a pause is left out of Ask, margin included.
    @Test func importedHistoryInAPauseIsLeftOut() async throws {
        let world = try PausedWorld()
        defer { world.remove() }
        let stretches = try #require(await world.marks.privateDayStretches())
        let start = askNoon("2026-11-29").addingTimeInterval(500)
        func touches(_ from: TimeInterval, _ to: TimeInterval) -> Bool {
            ImportedHistoryPrivacy.touchesPrivateDay(DateInterval(start: start.addingTimeInterval(from), end: start.addingTimeInterval(to)), stretches)
        }
        #expect(!touches(-900, -121))
        #expect(touches(-900, -119))
        #expect(touches(600, 700))
        #expect(!touches(1920, 2000))
    }
}
