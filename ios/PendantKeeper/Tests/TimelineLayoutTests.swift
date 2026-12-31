#if canImport(UIKit) && !SWIFT_PACKAGE
import AVFoundation
import PendantAssistant
import PendantConversations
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
            (3, -86400, "The bicycle shop can replace the chain tomorrow.")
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
