#if canImport(UIKit) && !SWIFT_PACKAGE
import AVFoundation
import PendantAssistant
import PendantAudio
import PendantConversations
import PendantCore
import PendantModels
import PendantTranscripts
import SoundAnalysis
import SwiftUI
import UIKit
import XCTest
@testable import PendantKeeper

/// Exercise the actual Today controls at the usable width inside an inset
/// grouped list. The old flexible row laid out one letter per line and was
/// hundreds of points taller than even the vertical fallback.
final class TimelineLayoutTests: XCTestCase {
    func testSystemClassifierReceivesSyntheticSilenceWithoutInferringTV() throws {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        let labels = request.knownClassifications.filter {
            ["television", "tv", "radio", "television_sound", "music", "applause", "cheering", "crowd", "clapping"].contains($0)
        }
        print("On-device playback cues supported by this OS \(labels.sorted())")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.update(repeating: 0, count: Int(buffer.frameLength))
        let evidence = try XCTUnwrap(LocalPlaybackProbe.evidence(in: buffer))
        XCTAssertFalse(evidence.supportsPlayback("Welcome back, thanks for joining us."))
    }

    private struct SampleMarks: PrivacyMarks {
        func privateRecordings(among ids: Set<String>) async -> Set<String> {
            ids.intersection(["synthdev:1:epoch1:4:0"])
        }
    }

    /// Only recognition is stubbed. Read the actual local WAV produced by the
    /// archive exporter and require the full four-second synthetic capture.
    private struct FixtureSpeech: Transcriber {
        func transcribe(audioURL: URL, recordingID: String, recordingStart: Date,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> TranscriptionResult {
            let file = try AVAudioFile(forReading: audioURL)
            XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
            XCTAssertEqual(file.length, 64_000)
            return .transcribed(Transcript(recordingID: recordingID, recordingStart: recordingStart,
                segments: [.init(startOffset: 0, endOffset: 3.5, text: "The lantern is ready.")],
                engine: .speechRecognizer, localeIdentifier: "en_US"))
        }
    }

    /// Continue the sync engine's new-year regression with the same real archive
    /// on the Simulator. The earlier clips must not delay the new conversation.
    @MainActor
    static func checkNewRecordingOnToday(archive: PendantCore.Archive, support: URL, january: Date) async throws {
        try archive.updateRecordingTimes()
        let index = try RecordingIndex(archive: archive, derivedRoot: support.appending(path: "Derived Audio"))
        let recordings = try index.refresh().listedRecordings
        let capture = try XCTUnwrap(recordings.first { $0.firstIndex == 196 })
        XCTAssertEqual(capture.calendarStart, january)
        XCTAssertEqual(capture.duration, 4, accuracy: 0.001)
        let older = (0..<257).map {
            TranscriptionRecording(id: "waiting-\($0)", start: january - 12 * 86_400 + Double($0),
                                   duration: 8, revision: "1")
        }
        let inputs = older + recordings.map(KeeperAutoTranscription.input)
        let store = try TranscriptStore(directory: support.appending(path: "Transcript Library"), timeZone: .current)
        let queue = AutoTranscriptionQueue(store: store, transcriber: FixtureSpeech(), minimumDuration: { 3 }) { nil }
        let pending = try await queue.refresh(inputs)
        XCTAssertEqual(pending, 258)
        try await queue.run(inputs, deadline: .now + 30, recentSince: january - 48 * 3600, olderLimit: 0, exportWAV: { id in
            XCTAssertEqual(id, capture.id)
            return try index.exportLocalWAV(capture)
        })
        let status = try await store.autoTranscriptionStatus()
        XCTAssertEqual(status.queuedCount, 257)
        XCTAssertEqual(status.coverage?.library.saved, 1)
        XCTAssertNil(status.lastFailure)
        let days = try await store.conversationDays()
        let latest = try XCTUnwrap(days.first)
        XCTAssertEqual(latest.day, "2027-01-02")
        let reader = ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: SampleMarks())
        let conversations = try await reader.recent(on: latest.day)
        let group = await TimelineDay.group(conversations, on: latest.day, zone: .current)
        let passage = try XCTUnwrap(group.conversations.first?.passages.first)
        XCTAssertEqual(passage.recordingID, capture.id)
        XCTAssertEqual(passage.text, "The lantern is ready.")
        let remaining = try await queue.refresh(inputs)
        XCTAssertEqual(remaining, 257, "A scan after replay must not requeue the new transcript")
    }

    @MainActor
    func testColdConversationFromPublishedPageBeforeAnyScanHonorsHeldMarks() async throws {
        let support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appending(path: "Archive")
        let archive = try PendantCore.Archive(root: root, backupRoot: nil)
        let scope = try PageScope(device: "synthdev", session: 7, epoch: "initial")
        // A synthetic page containing a single 20 ms packet at 15:06:40 UTC.
        let bytes = Data([16, 7, 40, 1, 50, 55, 8, 128, 184, 131, 161, 247, 50, 26, 46, 18, 44, 34, 40, 184])
            + Data(repeating: 1, count: 39) + Data([88, 1])
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let entry = try archive.captureEntry(storageBuffer: bytes, scope: scope, index: 1, day: "2025-06-15",
                                             receivedAt: date).entry
        try archive.updateRecordingTimes()
        archive.close()
        let store = try TranscriptStore(directory: support.appending(path: "Transcript Library"), timeZone: .gmt)
        let id = "synthdev:7:initial:1:0"
        let text = "Check the sailboat."
        let transcript = Transcript(recordingID: id, recordingStart: date,
            segments: [.init(startOffset: 0, endOffset: 0.02, text: text)], engine: .speechAnalyzer, localeIdentifier: "en_US")
        try await store.save(transcript, sourceRevision: .init(start: date, duration: 0.02, revision: "1:1:1"),
                             wallClockAt: nil)
        let index = ArchivePageIndex(requiresTrustedDates: true)
        let marks = StoredPrivacyMarks(library: AssistantLibrary(support: support),
                                       transcripts: FixedTranscriptSources([:]), archive: index)
        func readExcerpt() async throws -> [RecentConversation] {
            try await Meetings.preview(store: store, day: "2025-06-15", index: nil, privacy: marks, support: support)
        }
        let result = try await readExcerpt()
        XCTAssertEqual(result.flatMap(\.passages).map(\.text), [text])
        func open(_ offset: TimeInterval = 0) async throws -> ConversationExcerpt? {
            let route = MeetingRoute(day: "2025-06-15", anchor: .init(recordingID: id, offset: offset))
            return try await Meetings.opening(store: store, route: route, index: nil, privacy: marks, support: support)
        }
        let initial = try await open()
        XCTAssertEqual(initial?.passages.map(\.text), [text])
        let wrong = try await open(0.01)
        XCTAssertNil(wrong)
        XCTAssertNil(index.current, "A preview must never publish a partial clock to the app.")
        marks.pending.hold(.init(days: ["2025-06-15"]), key: "test")
        let hidden = try? await readExcerpt()
        XCTAssertTrue(hidden?.isEmpty ?? true)
        let blocked = try? await open()
        XCTAssertNil(blocked)
        marks.pending.release(key: "test")
        let restored = try await readExcerpt()
        XCTAssertEqual(restored.count, 1)
        let clock = ArchivePageClock(pages: [.init(device: "synthdev", session: 7, epoch: "initial", page: 1,
                                                  span: DateInterval(start: date, duration: 0.02))])
        XCTAssertTrue(index.publish(clock, from: index.beginScan()))
        let warm = try await open()
        XCTAssertEqual(warm?.passages.map(\.text), [text])
        marks.pending.hold(.init(days: ["2025-06-14"]), key: "unrelated")
        let held = try await open()
        XCTAssertNil(held, "Even a warm partial read needs an empty set of Private marks.")
        marks.pending.release(key: "unrelated")
        index.archiveDidChange()
        try Data([0]).write(to: root.appending(path: entry.rawPath))
        let damaged = try? await readExcerpt()
        XCTAssertTrue(damaged?.isEmpty ?? true)
        let unsafe = try? await open()
        XCTAssertNil(unsafe)
        XCTAssertNil(index.current)
    }

    @MainActor
    func testSavedConversationRowsOnTwoDaysBeforeSummarization() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }
        let store = try TranscriptStore(directory: support.appending(path: "Transcript Library"), timeZone: .gmt)
        let reader = ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: SampleMarks())
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Save in recognition order, intentionally different from recording order.
        for (page, offset, text) in [
            (5, 2400, "Welcome back to the show. Stay tuned for scenes from the next episode."),
            (2, 50, "We agreed to meet by the pier and check the lanterns before sunset."),
            (4, 1200, "Private sample that must not appear."),
            (1, 0, "We need two volunteers for the harbor festival."),
            (3, -86400, "Welcome back to the show. Can you call the bicycle shop tomorrow?")
        ] {
            let date = base.addingTimeInterval(Double(offset))
            let transcript = Transcript(recordingID: "synthdev:1:epoch1:\(page):0", recordingStart: date,
                segments: [.init(startOffset: 0, endOffset: 20, text: text)],
                engine: .speechAnalyzer, localeIdentifier: "en_US")
            try await store.save(transcript, sourceRevision: .init(start: date, duration: 20, revision: "\(page):\(page):1"),
                                 wallClockAt: nil)
        }
        let dates = try await store.conversationDays()
        let summaries = try await store.daysWithSummaries()
        XCTAssertEqual(dates.map(\.day), ["2023-11-14", "2023-11-13"])
        XCTAssertEqual(dates.map(\.recordings), [4, 1])
        XCTAssertTrue(summaries.isEmpty)
        var days: [TimelineDay] = []
        for date in dates {
            let items = try await reader.recent(on: date.day)
            days.append(await TimelineDay.group(items, on: date.day, zone: .gmt))
        }
        let newest = try XCTUnwrap(days.first)
        XCTAssertEqual(newest.playback.count, 1)
        XCTAssertEqual(newest.conversations.count, 2)
        let hidden = try XCTUnwrap(newest.conversations.first { $0.notes == nil })
        XCTAssertTrue(hidden.passages.isEmpty)
        // A host and someone in the room can share one recognition segment.
        let previous = try XCTUnwrap(days.last)
        XCTAssertTrue(previous.playback.isEmpty)
        let mixed = try XCTUnwrap(previous.conversations.first)
        XCTAssertTrue(mixed.possiblePlayback)
        XCTAssertFalse(mixed.foldAsPlayback(during: PlaybackTimes()))
        let visible = try XCTUnwrap(newest.conversations.first { $0.notes != nil })
        XCTAssertEqual(visible.passages.map(\.recordingID), ["synthdev:1:epoch1:1:0", "synthdev:1:epoch1:2:0"])
        let hits = try await store.search("episode")
        XCTAssertEqual(hits.count, 1)
        for (width, size) in [(CGFloat(260), DynamicTypeSize.large), (CGFloat(322), .accessibility1)] {
            let content = VStack(alignment: .leading, spacing: 16) {
                ForEach(days) { day in TimelineDayRows(group: day, written: nil, drafted: []) }
            }
            .environment(\.dynamicTypeSize, size)
            .environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .background(Color(uiColor: .systemBackground))
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width + 24, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 200)
            XCTAssertLessThan(image.size.height, size == .large ? 1100 : 2200)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Saved conversations \(Int(width))pt \(size)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testTodayMovesToNewYearEvenWhenAnOlderClipFinishesLast() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: support) }
        let store = try TranscriptStore(directory: support.appending(path: "Transcript Library"), timeZone: .gmt)
        let reader = ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: SampleMarks())
        let formatter = ISO8601DateFormatter()
        for (page, day, latest) in [(1, "2026-12-22", "2026-12-22"), (2, "2027-01-02", "2027-01-02"),
                                     (3, "2026-12-21", "2027-01-02")] {
            let date = try XCTUnwrap(formatter.date(from: "\(day)T12:00:00Z"))
            let transcript = Transcript(recordingID: "synthdev:1:epoch1:\(page):0", recordingStart: date,
                segments: [.init(startOffset: 0, endOffset: 20, text: "We checked the lanterns at the pier.")],
                engine: .speechAnalyzer, localeIdentifier: "en_US")
            try await store.save(transcript, sourceRevision: .init(start: date, duration: 20, revision: "\(page):\(page):1"),
                                 wallClockAt: nil)
            let dates = try await store.conversationDays()
            let first = try XCTUnwrap(dates.first)
            XCTAssertEqual(first.day, latest)
            let conversations = try await reader.recent(on: first.day)
            let group = await TimelineDay.group(conversations, on: first.day, zone: .gmt)
            XCTAssertEqual(group.id, latest)
            XCTAssertEqual(group.conversations.first?.passages.first?.recordingID,
                           "synthdev:1:epoch1:\(min(page, 2)):0")
        }
    }

    @MainActor
    func testFullPendantDetailsFitAndOpenSyncFromToday() throws {
        let navigation = KeeperNavigation()
        navigation.pendantSelection.section = .archive
        navigation.openPendantSync()
        XCTAssertEqual(navigation.tab, .pendant)
        XCTAssertEqual(navigation.pendantSelection.section, .sync)
        let detail = OldestPageIssue.encryptedAudio.explanation(page: 1_000_000)
        for (width, size) in [(CGFloat(260), DynamicTypeSize.large), (CGFloat(302), .accessibility2)] {
            let content = FullPendantMessage(checked: Date(timeIntervalSince1970: 1_798_905_600),
                                             latestDay: "Tuesday, Dec 22, 2026", detail: detail)
                .environment(\.dynamicTypeSize, size)
                .environment(\.locale, Locale(identifier: "en_US"))
                .frame(width: width, alignment: .leading)
                .padding(12)
                .background(Color(uiColor: .systemBackground))
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width + 24, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 140)
            XCTAssertLessThan(image.size.height, size == .large ? 510 : 1700)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Full Pendant on Today \(Int(width))pt \(size)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testDownloadAndConfirmedStorageRowsFitSmallPhonesAndLargeText() throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let window = SyncWindow(oldest: 1000, newest: 96_232, session: 52, freePages: 0, totalPages: 95_232)
        var progress = SyncEngine.Progress(window: window, started: start)
        progress.received = 42_000
        progress.firstPage = start
        progress.lastPage = start + 1_600
        progress.savedInWindow = 41_968
        progress.newInWindow = 32
        XCTAssertNotNil(progress.transferEstimate)
        for (width, size) in [(CGFloat(260), DynamicTypeSize.large), (CGFloat(302), .accessibility2)] {
            let content = VStack(alignment: .leading, spacing: 14) {
                ProgressRows(progress: progress, running: true)
                PendantSpaceStage(step: .downloading, verification: nil, freeing: nil)
                Divider()
                PendantSpaceReceipt(title: "Last confirmed Auto-free", freed: 95_168, remaining: 64, date: start - 86_400, earlier: true)
            }
            .environment(\.dynamicTypeSize, size)
            .environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .background(Color(uiColor: .systemBackground))
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width + 24, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 180)
            XCTAssertLessThan(image.size.height, size == .large ? 800 : 2100)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Download and storage \(Int(width))pt \(size)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testShortcutsFitSmallPhonesAndAccessibilityText() throws {
        for (width, size, limit) in [(CGFloat(244), DynamicTypeSize.large, CGFloat(255)),
                                     (CGFloat(296), .large, 240),
                                     (CGFloat(352), .large, 228),
                                     (CGFloat(272), .accessibility3, 900)] {
            let content = TodayAskEntry(privacyRevision: 0, openStarred: {}, openHistory: {}, openRecaps: {})
                .environment(KeeperAskService())
                .environment(KeeperNavigation())
                .environment(\.dynamicTypeSize, size)
                .environment(\.locale, Locale(identifier: "en_US"))
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(uiColor: .systemBackground))
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 60)
            XCTAssertLessThan(image.size.height, limit, "Shortcuts compressed or wrapping vertically at \(width)pt")
            let shot = XCTAttachment(image: image)
            shot.name = "Today shortcuts \(Int(width))pt \(size)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}
#endif
