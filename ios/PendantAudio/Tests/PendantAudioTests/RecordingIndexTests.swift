import Foundation
import PendantCore
@testable import PendantAudio
import XCTest

final class RecordingIndexTests: XCTestCase {
    func testTimelineReadsOnlyCoveredVerifiedPagesWithoutBuildingTheWholeIndex() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain(1...20, as: rig.scope.device, in: rig)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let root = rig.archive.root.resolvingSymlinksInPath()
        let cold = try RecordingIndex.previewSpans(in: root, scope: rig.scope, pages: 18...20)
        let open = try index.previewSpans(scope: rig.scope, pages: 18...20)
        XCTAssertEqual(cold.map(\.page), open.map(\.page))
        XCTAssertEqual(cold.map(\.span), open.map(\.span))
        XCTAssertThrowsError(try RecordingIndex.previewSpans(in: root, scope: rig.scope, pages: 19...21))
        XCTAssertThrowsError(try RecordingIndex.previewSpans(in: root, scope: rig.scope, pages: 0...UInt32.max))
        XCTAssertEqual(try index.previewSpans(scope: rig.scope, pages: 18...20).map(\.page), [18, 19, 20])
        XCTAssertThrowsError(try index.previewSpans(scope: rig.scope, pages: 19...21))
        XCTAssertThrowsError(try index.previewSpans(scope: rig.scope, pages: 0...UInt32.max))
        let first = try XCTUnwrap(rig.archive.committedEntry(scope: rig.scope, index: 1))
        try Data([0]).write(to: rig.archive.root.appending(path: first.rawPath))
        XCTAssertEqual(try index.previewSpans(scope: rig.scope, pages: 20...20).map(\.page), [20])
        XCTAssertThrowsError(try index.previewSpans(scope: rig.scope, pages: 1...1))
        XCTAssertThrowsError(try RecordingIndex.previewSpans(in: root, scope: rig.scope, pages: 1...1))
    }

    func testUntrustedClockJumpSplitsCalendarAudioAndKeepsOriginalBytes() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let normal = SyntheticArchive.timestamp
        let received = Date(timeIntervalSince1970: Double(normal) / 1_000)
        let stamps: [UInt64?] = [normal, 1_000, nil, normal + 172_800_001, normal + 1_000]
        var originals: [Data] = []
        for (offset, stamp) in stamps.enumerated() {
            let chunk = rig.message(2, rig.message(4, SyntheticArchive.packet) + rig.integer(11, 1))
            let page = (stamp.map { rig.integer(1, $0) } ?? Data()) + rig.message(3, chunk)
            let bytes = rig.integer(2, 7) + rig.integer(5, UInt64(offset + 1)) + rig.message(6, page)
            originals.append(bytes)
            try rig.archive.captureEntry(storageBuffer: bytes, scope: rig.scope, index: UInt32(offset + 1),
                                         day: "2025-06-15", receivedAt: received)
        }
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        XCTAssertThrowsError(try index.previewSpans(scope: rig.scope, pages: 1...2))
        for _ in 0..<2 {
            let scan = try index.refresh()
            XCTAssertEqual(scan.recordings.compactMap(\.calendarStart).count, 2)
            XCTAssertEqual(scan.recordings.filter { !$0.hasTrustedDate }.map(\.firstIndex).sorted(), [2, 3, 4])
            XCTAssertEqual(scan.audioByDay["Date unknown"]?.audio, 3)
            XCTAssertEqual(scan.audioByDay["2025-06-15"]?.audio, 2)
            XCTAssertTrue(scan.issues.isEmpty)
        }
        for (offset, original) in originals.enumerated() {
            let entry = try XCTUnwrap(rig.archive.committedEntry(scope: rig.scope, index: UInt32(offset + 1)))
            XCTAssertEqual(try rig.archive.verifiedPrimary(entry), original)
        }
    }

    private func saveAgain(_ pages: some Sequence<UInt32>, as device: String, in rig: SyntheticArchive) throws {
        for index in pages {
            try rig.capture(index, offset: UInt64(index) * 1_000, scope: PageScope(device: device, session: 7, epoch: "initial"))
        }
    }

    /// Each recording as "ID's device first-last".
    private func names(_ recordings: [Recording]) -> [String] {
        recordings.map { "\($0.scope.device) \($0.firstIndex)-\($0.lastIndex)" }.sorted()
    }

    /// Everything automatic transcription takes from a recording, and what playback and exports are bound to.
    private func input(_ recording: Recording) -> [String] {
        ["\(recording.id)", "\(recording.start)", "\(recording.duration)", "\(recording.firstIndex)", "\(recording.lastIndex)",
         "\(recording.pageCount)", "\(recording.inICloudDrive)", "\(recording.issues)", "\(recording.pageSpans)", recording.playbackRevision.digest]
    }

    /// Only a recording saved again in full is left out of the list. The scan itself keeps every recording and count.
    func testARecordingSavedAgainInFullIsListedOnce() throws {
        for (pages, copy, isDuplicate) in [(UInt32(1)...8, "new 1-8", true), (3...6, "new 3-6", true),
                                           (1...10, "new 1-10", false), (7...9, "new 7-9", false)] {
            let rig = try SyntheticArchive()
            defer { rig.close() }
            try saveAgain(1...8, as: "synthetic", in: rig)
            let file = rig.directory.appending(path: "ids.json")
            let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot, bluetoothIDs: BluetoothIDOrder(file: file))
            let before = try index.refresh()
            XCTAssertEqual(names(before.listedRecordings), ["synthetic 1-8"])
            XCTAssertTrue(before.samePages.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "one Bluetooth ID writes nothing")
            try saveAgain(pages, as: "new", in: rig)
            let after = try index.refresh()
            XCTAssertEqual(names(after.recordings), [copy, "synthetic 1-8"])
            XCTAssertEqual(names(after.listedRecordings), isDuplicate ? ["synthetic 1-8"] : [copy, "synthetic 1-8"])
            XCTAssertEqual(after.audioByDay["2025-06-15"]?.total, 8 + pages.count)
            XCTAssertEqual(after.samePages, [SamePages(session: 7, epoch: "initial", first: pages.lowerBound,
                                                       last: min(8, pages.upperBound), devices: ["new", "synthetic"])])
        }
    }

    /// A partial repeat is given to transcription exactly as if the other ID weren't there, so its words aren't made again.
    func testAPartialRepeatKeepsItsRecordingAndRevision() throws {
        let alone = try SyntheticArchive(), both = try SyntheticArchive()
        defer { alone.close(); both.close() }
        try saveAgain(3...4, as: "synthetic", in: both)
        for rig in [alone, both] { try saveAgain(1...7, as: "new", in: rig) }
        let expected = try RecordingIndex(archive: alone.archive, derivedRoot: alone.derivedRoot).refresh()
        let scan = try RecordingIndex(archive: both.archive, derivedRoot: both.derivedRoot).refresh()
        XCTAssertEqual(names(scan.listedRecordings), ["new 1-7", "synthetic 3-4"])
        XCTAssertEqual(scan.listedRecordings.filter { $0.scope.device == "new" }.map(input), expected.recordings.map(input))
        XCTAssertTrue(scan.issues.isEmpty)
    }

    /// Recordings left out of the list still report what is missing between them.
    func testAMissingPageIsStillReportedBetweenDuplicates() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain(1...3, as: "synthetic", in: rig)
        try saveAgain([1, 3], as: "new", in: rig)
        let scan = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot).refresh()
        XCTAssertEqual(names(scan.recordings), ["new 1-1", "new 3-3", "synthetic 1-3"])
        XCTAssertEqual(names(scan.listedRecordings), ["synthetic 1-3"])
        XCTAssertEqual(scan.issues.map(\.indices), [2...2])
        XCTAssertEqual(scan.issues.map(\.reason), [.missingPages])
    }

    func testADamagedEarlierCopyNeverHidesAGoodLaterOne() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain(1...3, as: "synthetic", in: rig)
        try saveAgain(1...3, as: "new", in: rig)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        XCTAssertEqual(names(try index.refresh().listedRecordings), ["synthetic 1-3"])
        let page = rig.archive.root.appending(path: try XCTUnwrap(rig.archive.committedEntry(scope: rig.scope, index: 2)).rawPath)
        try FileManager.default.removeItem(at: page)
        for damaged in [false, true] {
            if damaged { try Data("damaged".utf8).write(to: page) }
            let scan = try index.refresh()
            XCTAssertEqual(names(scan.listedRecordings), ["new 1-3", "synthetic 1-1", "synthetic 3-3"])
            XCTAssertEqual(scan.issues.map(\.scope), [rig.scope])
        }
    }

    func testARecordingWithADateIsNotGivenUpForOneWithout() throws {
        let received = Date(timeIntervalSince1970: Double(SyntheticArchive.timestamp) / 1_000)
        for firstHasDate in [false, true] {
            let rig = try SyntheticArchive()
            defer { rig.close() }
            for (device, hasDate) in [("synthetic", firstHasDate), ("new", !firstHasDate)] {
                let scope = try PageScope(device: device, session: 7, epoch: "initial")
                let page = rig.integer(1, SyntheticArchive.timestamp) + rig.message(3, rig.message(2, rig.message(4, SyntheticArchive.packet) + rig.integer(11, 1)))
                // Received days before the time it claims, a page's date isn't trusted.
                try rig.archive.captureEntry(storageBuffer: rig.integer(2, 7) + rig.integer(5, 1) + rig.message(6, page), scope: scope, index: 1,
                                             day: "2025-06-15", receivedAt: hasDate ? received : received.addingTimeInterval(-5 * 86_400))
            }
            let scan = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot).refresh()
            XCTAssertEqual(scan.recordings.filter(\.hasTrustedDate).map(\.scope.device), [firstHasDate ? "synthetic" : "new"])
            XCTAssertEqual(names(scan.listedRecordings), firstHasDate ? ["synthetic 1-1"] : ["new 1-1", "synthetic 1-1"])
        }
    }

    /// A copy in iCloud Drive isn't transcribed automatically or played offline, so one on this iPhone stays listed beside it.
    func testARecordingOnThisIPhoneIsNotGivenUpForOneInICloudDrive() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain([1], as: "synthetic", in: rig)
        try saveAgain([1], as: "new", in: rig)
        rig.archive.setOffloadStore(Drive())
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        XCTAssertEqual(names(try index.refresh().listedRecordings), ["synthetic 1-1"])
        for (device, listed) in [("synthetic", ["new 1-1", "synthetic 1-1"]), ("new", ["synthetic 1-1"])] {
            let entry = try XCTUnwrap(rig.archive.entries.first { $0.scope.device == device })
            XCTAssertEqual(try rig.archive.offload(entry, now: Date(timeIntervalSince1970: 1_800_000_000)) { true }, .offloaded)
            let scan = try index.refresh()
            XCTAssertEqual(scan.recordings.first { $0.scope.device == device }?.inICloudDrive, true)
            XCTAssertEqual(names(scan.listedRecordings), listed)
        }
    }

    /// Several IDs with some copies missing: one listed recording must hold all of a copy. Two shorter ones that only do so
    /// together could both be skipped as short clips.
    func testOneListedRecordingMustHoldTheWholeCopy() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain(1...4, as: "synthetic", in: rig)
        try saveAgain(3...8, as: "new", in: rig)
        try saveAgain(2...7, as: "a-third", in: rig)
        try saveAgain(6...9, as: "b-fourth", in: rig)
        try saveAgain(2...6, as: "c-fifth", in: rig)
        // The list can't be saved or read, which never fails the scan.
        let file = rig.directory.appending(path: "ids.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let scan = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot, bluetoothIDs: BluetoothIDOrder(file: file)).refresh()
        XCTAssertEqual(names(scan.listedRecordings), ["a-third 2-7", "b-fourth 6-9", "new 3-8", "synthetic 1-4"])
        XCTAssertEqual(scan.recordings.count, 5)
        for copy in scan.recordings where scan.duplicates.contains(copy.id) {
            XCTAssertTrue(scan.listedRecordings.contains { $0.duration >= copy.duration && $0.firstIndex <= copy.firstIndex && $0.lastIndex >= copy.lastIndex })
        }
    }

    /// A one-hour split inside a page falls elsewhere when a copy starts later. One recording must hold every packet.
    func testRecordingsSplitInsideAPageAreComparedByPacket() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try saveAgain(1...4, as: "synthetic", in: rig)
        try saveAgain(2...4, as: "new", in: rig)
        for lastSaved in [UInt32(3), 4] {
            var grouping = RecordingGroups(root: rig.archive.root, maximumGap: 30)
            for entry in rig.archive.entries.sorted(by: { ($0.scope.device, $0.index) < ($1.scope.device, $1.index) })
            where entry.scope.device == "new" || entry.index <= lastSaved {
                grouping.add(entry, result: .audio(timestamp: SyntheticArchive.timestamp + UInt64(entry.index), packets: 70_000))
            }
            var scan = grouping.finish()
            try scan.markDuplicates(order: ["synthetic", "new"])
            XCTAssertEqual(names(scan.recordings), ["new 2-4", "new 4-4", "synthetic 1-3", lastSaved == 4 ? "synthetic 3-4" : "synthetic 3-3"])
            XCTAssertEqual(names(scan.listedRecordings).filter { $0.hasPrefix("new") }, lastSaved == 4 ? ["new 2-4"] : ["new 2-4", "new 4-4"])
        }
    }

    /// Different bytes under one page number are different recordings: both stay.
    func testTheSamePageNumberWithDifferentAudioListsBoth() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        try rig.capture(1, offset: 5_000, scope: PageScope(device: "new", session: 7, epoch: "initial"))
        let scan = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot).refresh()
        XCTAssertEqual(names(scan.listedRecordings), ["new 1-1", "synthetic 1-1"])
        XCTAssertTrue(scan.samePages.isEmpty)
    }

    func testLegacyArchivePublishesItsTrustedDateAndSplitsTheVetoedPageOnRelaunch() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let start = Date(timeIntervalSince1970: Double(SyntheticArchive.timestamp) / 1_000)
        try rig.capture(1)
        try rig.capture(2, offset: 1_000)
        let root = rig.archive.root
        rig.archive.close()
        let files = FileManager.default
        try files.removeItem(at: root.appending(path: "clock-holds"))
        let scopes = try files.contentsOfDirectory(at: root.appending(path: "ledger/index"), includingPropertiesForKeys: nil)
        let scope = try XCTUnwrap(scopes.first)
        for page in [1, 2] {
            try files.setAttributes([.modificationDate: start.addingTimeInterval(-48 * 3600)],
                                    ofItemAtPath: scope.appending(path: "\(page).json").path)
        }
        for launch in 0..<2 {
            let archive = try Archive(root: root, backupRoot: nil)
            defer { archive.close() }
            let index = try RecordingIndex(archive: archive, derivedRoot: rig.derivedRoot)
            if launch == 0 {
                XCTAssertThrowsError(try index.refresh())
                XCTAssertFalse(files.fileExists(atPath: rig.derivedRoot.path))
                while !archive.recordingTimeProgress.complete { try archive.updateRecordingTimes() }
            }
            let snapshot = try index.refresh()
            XCTAssertEqual(snapshot.recordings.compactMap(\.calendarStart), [start])
            XCTAssertEqual(snapshot.recordings.filter { !$0.hasTrustedDate }.map(\.firstIndex), [2])
            XCTAssertEqual(snapshot.audioByDay["2025-06-15"]?.audio, 1)
            XCTAssertEqual(snapshot.audioByDay["Date unknown"]?.audio, 1)
        }
    }

    private func checkpointFiles(_ index: RecordingIndex) throws -> [URL] {
        let directory = try index.workingDirectory().appending(path: "page-index")
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }

    @MainActor
    func testRecordingLibraryKeepsTheSameScanWhenItsViewLeavesAndReturns() async throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let load = RecordingLibraryLoad()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        var publications = 0
        let firstView = Task {
            await load.refresh(id: 0, makeIndex: {
                signal.yield(())
                guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                return index
            }, onRefresh: { _ in publications += 1 })
        }
        for await _ in started { break }
        XCTAssertTrue(load.isLoading)
        firstView.cancel()

        let returningView = Task {
            await load.refresh(id: 0, makeIndex: {
                XCTFail("Returning must reuse the active scan")
                return index
            }, onRefresh: { _ in XCTFail("The active scan publishes its result") })
        }
        resume.signal()
        await returningView.value
        await firstView.value
        signal.finish()
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(load.library?.snapshot.recordings.first?.pageCount, 1)
        XCTAssertFalse(load.isLoading)

        await load.refresh(id: 0, makeIndex: {
            XCTFail("Returning to the finished list must reuse the snapshot")
            return index
        }, onRefresh: { _ in XCTFail("The finished list is already published") })

        try rig.capture(2, offset: 20)
        load.invalidate()
        XCTAssertEqual(load.library?.snapshot.recordings.first?.pageCount, 1, "Keep the previous list during a refresh")
        await load.refresh(id: 1, makeIndex: { index }, onRefresh: { _ in publications += 1 })
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(load.library?.snapshot.recordings.first?.pageCount, 2)
    }

    private final class Drive: ArchiveCloudStore, @unchecked Sendable {
        var available = true
        var data = Data()
        var manifest = Data()
        var downloaded = false
        var pendingReads = 0
        var requests = 0
        func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) { data = bytes; self.manifest = manifest }
        func withSnapshot(for entry: LedgerEntry, _ body: (Data, Data, () throws -> Bool) throws -> Void) throws {
            try body(data, manifest, { true })
        }
        func contentsOrRequestDownload(for entry: LedgerEntry) -> Data? {
            requests += 1
            if pendingReads > 0 { pendingReads -= 1; return nil }
            return downloaded ? data : nil
        }
        func evictCachedPage(for entry: LedgerEntry) {}
    }

    @MainActor
    func testOffloadPreservesRecordingAndTranscriptIdentityAfterIndexCacheRemoval() async throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let first = try XCTUnwrap(index.refresh().recordings.first)
        let drive = Drive()
        rig.archive.setOffloadStore(drive)
        let entry = try XCTUnwrap(rig.archive.entries.first)
        XCTAssertEqual(try rig.archive.offload(entry, now: Date(timeIntervalSince1970: 1_800_000_000)) { true }, .offloaded)
        XCTAssertThrowsError(try index.exportLocalWAV(first))
        XCTAssertEqual(drive.requests, 0)
        try FileManager.default.removeItem(at: try XCTUnwrap(checkpointFiles(index).first))
        let remote = try XCTUnwrap(index.refresh().recordings.first)
        XCTAssertEqual(first.id, remote.id)
        XCTAssertEqual(first.duration, remote.duration)
        XCTAssertTrue(remote.inICloudDrive)
        XCTAssertEqual(drive.requests, 0)
        XCTAssertFalse(try index.prepareDownload(remote, page: 0))
        drive.downloaded = true
        XCTAssertTrue(try index.prepareDownload(remote, page: 0))
        drive.pendingReads = 1
        let before = drive.requests
        var progress: [Int] = []
        try await index.prepareDownload(remote) { progress.append($0) }
        XCTAssertEqual(drive.requests, before + 2)
        XCTAssertEqual(progress, [1])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try index.exportOgg(remote).path))
        drive.data = Data([9])
        XCTAssertThrowsError(try index.prepareDownload(remote, page: 0))
    }

    func testEncryptionMarkerAndUnrecognizedDataStayDistinctAcrossCacheUpgrade() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:268-276,
        // proto/flash_page.proto:14-20,23-64. Same synthetic log and encrypted field as RecordingBoundaryTests.
        func capture(_ number: UInt32, chunk: Data) throws {
            let page = rig.integer(1, SyntheticArchive.timestamp) + rig.message(3, chunk)
            let raw = rig.integer(2, UInt64(rig.scope.session)) + rig.integer(5, UInt64(number)) + rig.message(6, page)
            try rig.capture(number, bytes: raw)
        }
        let log = rig.message(10, Data((0...255).map(UInt8.init)))
        let marked = rig.message(2, rig.message(13, rig.message(2, Data(repeating: 77, count: 100))))
        try rig.capture(1)
        try capture(2, chunk: log)
        try capture(3, chunk: log)
        try capture(4, chunk: marked)
        try rig.capture(5, offset: 1_000)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let first = try index.refresh()
        XCTAssertEqual(first.issues.map(\.reason), [.unrecognizedData, .unrecognizedData, .encryptedPage])
        let coverage = try XCTUnwrap(first.audioByDay["2025-06-15"])
        XCTAssertEqual(coverage.total, 5)
        XCTAssertEqual(coverage.audio, 2)
        XCTAssertEqual(coverage.deviceData, 2)
        XCTAssertEqual(coverage.encrypted, 1)
        XCTAssertNil(coverage.missingAudioExplanation)
        XCTAssertEqual(first.recordings.map(\.firstIndex), [5, 1])
        XCTAssertTrue(first.recordings.allSatisfy { $0.pageCount == 1 && $0.issues == first.issues })
        XCTAssertEqual(RecordingIssue.groupedForDisplay(first.issues).map(\.indices), [2...3, 4...4])
        XCTAssertEqual(first.issues.map(\.indices), [2...2, 3...3, 4...4])

        // Simulate a pre-upgrade checkpoint with matching file stamps but no marker evidence.
        let url = try XCTUnwrap(checkpointFiles(index).first)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var pages = try XCTUnwrap(json["pages"] as? [String: [String: Any]])
        for key in pages.keys {
            pages[key]?.removeValue(forKey: "hasEncryptedAudioRecord")
            pages[key]?.removeValue(forKey: "packetlessLayout")
        }
        json["pages"] = pages
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
        let reopened = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        XCTAssertEqual(try reopened.refresh().issues, first.issues)
        XCTAssertEqual(try reopened.refresh().audioByDay, first.audioByDay)
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let saved = try XCTUnwrap(updated["pages"] as? [String: [String: Any]])
        let markers = saved.values.compactMap { $0["hasEncryptedAudioRecord"] as? Bool }
        XCTAssertEqual(markers.count, 3)
        XCTAssertEqual(markers.filter { $0 }.count, 1)
        XCTAssertEqual(try reopened.refresh().issues, first.issues)

        // Offload receipts carry the original conservative classification only.
        let drive = Drive()
        rig.archive.setOffloadStore(drive)
        let entry = try XCTUnwrap(rig.archive.entries.first { $0.index == 2 })
        XCTAssertEqual(try rig.archive.offload(entry, now: Date(timeIntervalSince1970: 1_800_000_000)) { true }, .offloaded)
        let remote = try reopened.refresh()
        XCTAssertEqual(remote.issues.map(\.reason), [.unavailableAudio, .unrecognizedData, .encryptedPage])
        XCTAssertEqual(remote.audioByDay["2025-06-15"]?.unavailable, 1)
        XCTAssertEqual(drive.requests, 0)
    }

    func testParallelIndexRechecksDatesAndPreservesPlaybackAcrossCheckpoints() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        for page in UInt32(1)...513 { try rig.capture(page, offset: UInt64(page) * 20) }
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let first = try index.refresh()
        XCTAssertEqual(first.recordings.map(\.pageCount), [513])
        XCTAssertEqual(try checkpointFiles(index).count, 5)
        let cached = try index.refresh()
        XCTAssertEqual(cached.recordings.map(\.playbackRevision), first.recordings.map(\.playbackRevision))
        // The page checkpoint is intact, but a missing date receipt must split
        // the trusted run and keep just that page off the calendar.
        let receipts = rig.archive.root.appending(path: "clock-holds")
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("d") })
        try FileManager.default.removeItem(at: folder.appending(path: "256"))
        let changed = try index.refresh()
        XCTAssertEqual(changed.recordings.filter(\.hasTrustedDate).map(\.pageCount), [257, 255])
        XCTAssertEqual(changed.recordings.filter { !$0.hasTrustedDate }.map(\.firstIndex), [256])
        XCTAssertEqual(changed.audioByDay[Recording.unknownDateLabel]?.audio, 1)
        XCTAssertTrue(changed.issues.isEmpty)
    }

    func testDeviceOnlyDayBecomesPlayableWhenAudioArrivesInSameSession() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        // Exercise the multi-batch path and then its cached results. No
        // recording boundaries or synthetic packets in the status pages.
        let chunk = rig.message(6, rig.integer(1, 10))
        for index: UInt32 in 1...513 {
            let page = rig.integer(1, SyntheticArchive.timestamp + UInt64(index) * 60_000) + rig.message(3, chunk)
            let raw = rig.integer(2, UInt64(rig.scope.session)) + rig.integer(5, UInt64(index)) + rig.message(6, page)
            try rig.capture(index, bytes: raw)
        }
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let empty = try index.refresh()
        let day = try XCTUnwrap(empty.audioByDay["2025-06-15"])
        XCTAssertTrue(empty.recordings.isEmpty)
        XCTAssertEqual(day.deviceData, 513)
        XCTAssertEqual(day.missingAudioExplanation,
                       "Keeper recognized device updates but couldn’t find audio in the saved pages.")
        XCTAssertEqual(try index.refresh().audioByDay, empty.audioByDay)
        try rig.capture(514, offset: 514 * 60_000)
        let updated = try index.refresh()
        XCTAssertEqual(updated.recordings.map(\.firstIndex), [514])
        XCTAssertEqual(updated.audioByDay["2025-06-15"]?.total, 514)
        XCTAssertNil(updated.audioByDay["2025-06-15"]?.missingAudioExplanation)
    }

    func testUnknownOrUnreadablePageCannotBeCalledDeviceOnly() {
        var day = RecordingDayCoverage()
        day.add(.skipped, layout: .deviceData)
        day.add(.issue(.unrecognizedData), layout: .unknown)
        XCTAssertEqual(day.unknown, 1)
        XCTAssertFalse(day.missingAudioExplanation?.contains("device updates") == true)
        day.add(.issue(.unreadablePage), layout: nil)
        XCTAssertTrue(day.missingAudioExplanation?.contains("couldn’t check") == true)
        day.add(.issue(.unsupportedPackets), layout: nil)
        day.add(.skipped, layout: .audioField)
        XCTAssertEqual(day.unsupported, 1)
        XCTAssertEqual(day.audioFieldOnly, 1)
        XCTAssertEqual(day.total, 5)
    }

    func testDisplayGroupsRespectScopeReasonGapsAndIndexLimits() throws {
        let base = try PageScope(device: "first", session: 1, epoch: "one")
        let device = try PageScope(device: "second", session: 1, epoch: "one")
        let session = try PageScope(device: "second", session: 2, epoch: "one")
        let epoch = try PageScope(device: "second", session: 2, epoch: "two")
        func issue(_ scope: PageScope, _ index: UInt32, _ reason: RecordingIssue.Reason = .encryptedPage) -> RecordingIssue {
            RecordingIssue(scope: scope, indices: index...index, reason: reason)
        }
        let separate = [issue(base, 1), issue(device, 2), issue(session, 3), issue(epoch, 4),
                        issue(epoch, 6), issue(epoch, 7, .hashMismatch), issue(epoch, 8),
                        issue(epoch, .max), issue(epoch, 0)]
        XCTAssertEqual(RecordingIssue.groupedForDisplay(separate), separate)
        let gaps = [RecordingIssue(scope: base, indices: 2...5, reason: .missingPages),
                    issue(base, 6, .missingPages)]
        XCTAssertEqual(RecordingIssue.groupedForDisplay(gaps), [
            RecordingIssue(scope: base, indices: 2...6, reason: .missingPages)
        ])
        let run = (1...10_000).map { issue(base, UInt32($0)) }
        XCTAssertEqual(RecordingIssue.groupedForDisplay(run), [
            RecordingIssue(scope: base, indices: 1...10_000, reason: .encryptedPage)
        ])
    }

    func testGroupsPagesAndReportsIssues() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let other = try PageScope(device: rig.scope.device, session: 8, epoch: rig.scope.epoch)
        let laterEpoch = try PageScope(device: rig.scope.device, session: 8, epoch: "later")
        try rig.capture(2, offset: 30_000, packets: [SyntheticArchive.packet, SyntheticArchive.packet])
        try rig.capture(1)
        try rig.capture(4, offset: 31_000)
        try rig.capture(5, offset: 61_001)
        try rig.capture(6, offset: 61_002, bytes: Data([0xff]))
        try rig.capture(7, offset: 61_003, packets: [])
        try rig.capture(8, offset: 61_004)
        try rig.capture(9, offset: 61_005, scope: other)
        try rig.capture(10, offset: 61_006, scope: laterEpoch)
        try rig.capture(11, offset: 61_005, scope: laterEpoch)

        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        var progress: [Int] = []
        let snapshot = try index.refresh { progress.append($0) }
        XCTAssertEqual(progress, [1, 10])
        XCTAssertEqual(snapshot.recordings.map(\.firstIndex), [10, 9, 11, 8, 5, 4, 1])
        XCTAssertEqual(snapshot.recordings.map(\.lastIndex), [10, 9, 11, 8, 5, 4, 2])
        let first = try XCTUnwrap(snapshot.recordings.last)
        XCTAssertEqual(first.scope, rig.scope)
        XCTAssertEqual(first.pageCount, 2)
        XCTAssertEqual(first.duration, 0.06, accuracy: 0.000_001)
        XCTAssertEqual(first.start, Date(timeIntervalSince1970: Double(SyntheticArchive.timestamp) / 1_000))
        XCTAssertEqual(first.wallClockDate(atAudioOffset: 0.02), first.start.addingTimeInterval(30))
        XCTAssertEqual(first.wallClockDate(atAudioOffset: first.duration), first.start.addingTimeInterval(30.04))
        XCTAssertEqual(snapshot.issues.map(\.reason), [.missingPages, .malformedPage])
        XCTAssertEqual(snapshot.issues.map(\.indices), [3...3, 6...6])
        XCTAssertEqual(first.issues, [snapshot.issues[0]])
        XCTAssertEqual(snapshot.recordings.filter { $0.issues.contains(snapshot.issues[1]) }.map(\.firstIndex), [8, 5])

        let strict = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot, maximumGap: 1)
        XCTAssertEqual(try strict.refresh().recordings.count, 8)
    }

    func testRecordingBoundaryPagesPlayAndABoundaryOnlyPageIsSkipped() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1, boundary: 8)
        try rig.capture(2, offset: 1_000, boundary: 9)
        try rig.capture(3, offset: 1_020, packets: [], boundary: 9)
        let snapshot = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot).refresh()
        XCTAssertEqual(snapshot.issues, [])
        let recording = try XCTUnwrap(snapshot.recordings.first)
        XCTAssertEqual(snapshot.recordings.count, 1)
        XCTAssertEqual(recording.firstIndex, 1)
        XCTAssertEqual(recording.lastIndex, 2)
        XCTAssertEqual(recording.duration, 0.04, accuracy: 0.000_001)
    }

    /// PR #15 round-4 review, P3 at RecordingIndex.swift:71. A stop flag beside TOC-like PCM was one salvaged frame of an
    /// `.unverified` page under 1e49a56; the current parser calls it malformed. The index cached under 1e49a56 survived
    /// the upgrade, so the recording was still listed and export failed with `malformedPage`. A cache records the
    /// parser revision that built it, and a cache from another revision is rebuilt.
    func testACacheFromAnotherParserRevisionIsRebuilt() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let pcm = Data([0xb8]) + Data(repeating: 0, count: 63)
        let page = rig.integer(1, SyntheticArchive.timestamp)
            + rig.message(3, rig.message(2, rig.integer(9, 1) + rig.message(1, pcm)))
        let raw = rig.integer(2, 7) + rig.integer(5, 100) + rig.message(6, page)
        XCTAssertEqual(FlashPage.trialPage(storageBuffer: raw).classification, .malformed)
        try rig.capture(100, bytes: raw)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        XCTAssertEqual(try index.refresh().recordings.count, 0)
        let cacheURL = try XCTUnwrap(checkpointFiles(index).first)
        let built = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])

        /// The current cache, with each page as 1e49a56 parsed these bytes: one supported frame, `.unverified`.
        func writeEarlierParse(_ header: (inout [String: Any]) -> Void) throws {
            var json = built
            var pages = try XCTUnwrap(json["pages"] as? [String: [String: Any]])
            for key in pages.keys {
                pages[key]?["classification"] = "unverified"
                pages[key]?["packetCount"] = 1
                pages[key]?["supportedPackets"] = true
            }
            json["pages"] = pages
            header(&json)
            try JSONSerialization.data(withJSONObject: json).write(to: cacheURL)
        }

        // Control: under the revision that built it, the cache is trusted, so the doctored page is listed.
        try writeEarlierParse { _ in }
        let trusted = try index.refresh()
        XCTAssertEqual(trusted.recordings.count, 1)
        let stale = try XCTUnwrap(trusted.recordings.first)
        XCTAssertThrowsError(try index.exportOgg(stale))

        // The upgrade: a version-1 cache, as 1e49a56 and e10bb85 wrote it, is ignored and every page is parsed again.
        try writeEarlierParse { json in
            json["version"] = 1
            json.removeValue(forKey: "interpretation")
        }
        let rebuilt = try index.refresh()
        XCTAssertEqual(rebuilt.recordings.count, 0)
        XCTAssertEqual(rebuilt.issues.map(\.reason), [.malformedPage])
        let rewritten = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
        XCTAssertEqual(rewritten["version"] as? Int, built["version"] as? Int)
        let pages = try XCTUnwrap(rewritten["pages"] as? [String: [String: Any]])
        XCTAssertEqual(pages.values.map { $0["classification"] as? String }, ["malformed"])

        // A cache from an earlier parser revision under the current cache format is ignored too.
        if let revision = built["interpretation"] as? Int {
            try writeEarlierParse { $0["interpretation"] = revision - 1 }
            XCTAssertEqual(try index.refresh().recordings.count, 0)
        } else {
            XCTFail("The cache does not record the parser revision that built it")
        }
        // The rebuild leaves the archive untouched.
        XCTAssertEqual(rig.archive.entries.count, 1)
        XCTAssertEqual(try rig.archive.verifiedPrimary(try XCTUnwrap(rig.archive.entries.first)), raw)
    }

    func testCancelledScanKeepsCompletedBatchForNextLaunch() async throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        for page in UInt32(126)...382 {
            try rig.capture(page, offset: UInt64(page - 126) * 20)
        }
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let worker = Task.detached {
            try index.refresh { count in
                if count == 64 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await worker.value
            XCTFail("The scan should have been cancelled")
        } catch is CancellationError {}

        let completed = try checkpointFiles(index)
        XCTAssertEqual(completed.count, 1)
        let checkpoint = try XCTUnwrap(completed.first)
        let saved = try Data(contentsOf: checkpoint)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let pages = try XCTUnwrap(json["pages"] as? [String: [String: Any]])
        XCTAssertEqual(Set(pages.keys.map { URL(fileURLWithPath: $0).lastPathComponent }), ["126.page", "127.page"])

        rig.archive.close()
        let archive = try Archive(root: rig.archive.root, backupRoot: nil)
        defer { archive.close() }
        let reopened = try RecordingIndex(archive: archive, derivedRoot: rig.derivedRoot)
        var progress: [RecordingIndex.IndexProgress] = []
        let recordings = try reopened.refresh(reporting: { progress.append($0) }).recordings
        XCTAssertEqual(recordings.first?.pageCount, 257)
        XCTAssertEqual(Array(progress.prefix(3)), [.readingLedger(entries: 0), .readingLedger(entries: 256),
                                                  .checkingPages(checked: 0, total: 257)])
        XCTAssertEqual(progress.last, .checkingPages(checked: 257, total: 257))
        XCTAssertEqual(try Data(contentsOf: checkpoint), saved)
        XCTAssertEqual(try checkpointFiles(reopened).count, 3)
    }

    func testLegacyCacheMigratesToCheckpoints() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let saved = try XCTUnwrap(index.refresh().recordings.first)
        let checkpoint = try XCTUnwrap(checkpointFiles(index).first)
        let legacy = try index.workingDirectory().appending(path: "index.json")
        try FileManager.default.moveItem(at: checkpoint, to: legacy)

        let migrated = try XCTUnwrap(index.refresh().recordings.first)
        XCTAssertEqual(migrated.playbackRevision, saved.playbackRevision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testCheckpointMigrationSeparatesSessionsAndRetiresOversizedLegacyIndex() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        _ = try index.refresh()
        let original = try XCTUnwrap(checkpointFiles(index).first)
        let oldName = hexDigest(Data("synthetic:initial:0".utf8)) + ".json"
        let shared = original.deletingLastPathComponent().appending(path: oldName)
        try FileManager.default.moveItem(at: original, to: shared)
        let legacy = try index.workingDirectory().appending(path: "index.json")
        try Data(repeating: 32, count: 4 * 1024 * 1024 + 1).write(to: legacy)
        try rig.capture(1, offset: 5_000, scope: PageScope(device: "synthetic", session: 8, epoch: "initial"))

        let rebuilt = try index.refresh()
        XCTAssertTrue(rebuilt.issues.isEmpty)
        XCTAssertEqual(rebuilt.recordings.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let files = try checkpointFiles(index)
        XCTAssertEqual(files.count, 2)
        let saved = try files.map { try Data(contentsOf: $0) }
        XCTAssertEqual(try index.refresh().recordings.count, 2)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, saved)
    }

    func testLegacyCleanupCannotDeleteADirectory() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let legacy = try index.workingDirectory().appending(path: "index.json")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let marker = legacy.appending(path: "keep")
        try Data([1]).write(to: marker)
        _ = try index.refresh()
        XCTAssertEqual(try Data(contentsOf: marker), Data([1]))
    }

    func testIncrementalRefreshInvalidatesChangedRawFiles() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let first = try XCTUnwrap(index.refresh().recordings.first)
        let cache = try XCTUnwrap(checkpointFiles(index).first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
        try rig.capture(2, offset: 20)
        try rig.capture(3, offset: 40)
        let extended = try XCTUnwrap(index.refresh().recordings.first)
        XCTAssertEqual(extended.id, first.id)
        XCTAssertNotEqual(extended.playbackRevision, first.playbackRevision)
        XCTAssertEqual(try index.refresh().recordings.first?.playbackRevision, extended.playbackRevision)
        XCTAssertEqual(extended.lastIndex, 3)
        XCTAssertEqual(extended.pageCount, 3)

        let entries = rig.archive.entries.sorted { $0.index < $1.index }
        let changed = rig.archive.root.appending(path: entries[1].rawPath)
        let removed = rig.archive.root.appending(path: entries[2].rawPath)
        let clean = try Data(contentsOf: changed)
        var corrupt = clean
        corrupt[corrupt.startIndex] ^= 1
        try corrupt.write(to: changed, options: .atomic)
        try FileManager.default.removeItem(at: removed)
        let stale = try index.refresh()
        XCTAssertEqual(stale.recordings.map(\.id), [first.id])
        XCTAssertEqual(stale.issues.map(\.reason), [.hashMismatch, .unreadablePage])
        XCTAssertEqual(stale.recordings.first?.issues, stale.issues)
        XCTAssertThrowsError(try index.exportOgg(extended))

        try clean.write(to: changed, options: .atomic)
        try Data("invalid cache".utf8).write(to: cache)
        let recovered = try index.refresh()
        XCTAssertEqual(recovered.recordings.first?.lastIndex, 2)
        XCTAssertEqual(recovered.issues.map(\.reason), [.unreadablePage])
    }

    func testHourLimitSplitsInsidePageAndKeepsPacketOffsets() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        try rig.capture(2)
        let entries = rig.archive.entries.sorted { $0.index < $1.index }
        var groups = RecordingGroups(root: rig.archive.root, maximumGap: 30)
        groups.add(entries[0], result: .audio(timestamp: SyntheticArchive.timestamp, packets: 179_999))
        groups.add(entries[1], result: .audio(timestamp: SyntheticArchive.timestamp, packets: 3))
        let recordings = groups.finish().recordings.reversed()
        XCTAssertEqual(recordings.map(\.duration), [3_600, 0.04])
        XCTAssertEqual(recordings.map(\.pageCount), [2, 1])
        XCTAssertEqual(recordings.map { $0.slices.last?.packets }, [0..<1, 1..<3])
        XCTAssertEqual(Set(recordings.map(\.id)).count, 2)
        let split = try XCTUnwrap(recordings.last)
        XCTAssertEqual(split.wallClockDate(atAudioOffset: 0),
                       Date(timeIntervalSince1970: Double(SyntheticArchive.timestamp) / 1_000).addingTimeInterval(0.02))
    }

    func testHourOfPageTimestampsSplitsEvenWhenAudioIsShort() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1)
        try rig.capture(2, offset: 3_600_000)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot, maximumGap: 3_600)
        XCTAssertEqual(try index.refresh().recordings.map(\.firstIndex), [2, 1])
    }

    func testRejectsCacheInsideArchiveIncludingThroughSymlink() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let internalRoot = rig.archive.root.appending(path: "raw/cache")
        XCTAssertThrowsError(try RecordingIndex(archive: rig.archive, derivedRoot: internalRoot))
        let alias = rig.directory.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: rig.archive.root)
        XCTAssertThrowsError(try RecordingIndex(archive: rig.archive, derivedRoot: alias.appending(path: "raw/cache")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: internalRoot.path))
    }
}
