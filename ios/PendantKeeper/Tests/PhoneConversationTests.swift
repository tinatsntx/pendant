import Foundation
import XCTest
@testable import PendantKeeper

final class PhoneConversationTests: XCTestCase {
    private func app(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("App/" + file), encoding: .utf8)
    }

    @MainActor
    func testContinuousSpeechReusesOnlyItsOwnStableScan() async throws {
        let input = SpeechJobInput<Int>()
        var generation: UInt64 = 7
        var unlocked = true
        var reads = 0
        let start = ContinuousClock.now
        func pass(_ elapsed: Int, changeDuringRead: Bool = false) async throws -> Int {
            try await input.read(generation: { generation }, usable: { unlocked },
                                 now: start.advanced(by: .seconds(elapsed))) {
                reads += 1
                if changeDuringRead { generation += 1 }
                return reads
            }
        }
        let first = try await pass(0)
        let next = try await pass(60)
        XCTAssertEqual([first, next], [1, 1])
        let expired = try await pass(900)
        XCTAssertEqual(expired, 2)
        generation += 1
        let interrupted = try await pass(910, changeDuringRead: true)
        let afterChange = try await pass(911)
        XCTAssertEqual([interrupted, afterChange], [3, 4])
        unlocked = false
        let locked = try await pass(912)
        unlocked = true
        let afterLock = try await pass(913)
        XCTAssertEqual([locked, afterLock], [5, 6])
        input.invalidate()
        let fresh = try await pass(914)
        XCTAssertEqual(fresh, 7)
        let other = SpeechJobInput<Int>()
        let secondJob = try await other.read(generation: { generation }, usable: { true }) { 8 }
        XCTAssertEqual(secondJob, 8)
    }

    func testMeetingSetupHasWorkingDestinationsAndSeparateTVControls() throws {
        let today = try app("RecentConversations.swift")
        XCTAssertFalse(today.contains("MeetingSetupRows"))
        XCTAssertTrue(try app("KeeperViews.swift").contains("MeetingSetupRows"))
        XCTAssertTrue(today.contains("ChatGPTAccountGuide()"))
        XCTAssertFalse(today.contains("ChatGPT & TV mode"))
        XCTAssertFalse(today.contains("Settings → Apple Intelligence & Siri → ChatGPT"))
        let guide = try app("MeetingSetup.swift")
        XCTAssertTrue(guide.contains("keeper.meetingAutomation.enabledSince"))
        XCTAssertTrue(guide.contains("keeper.meetingAutomation.lastSave"))
        XCTAssertTrue(guide.contains("keeper.notesGuide.page"))
        XCTAssertTrue(guide.contains("UIApplication.openSettingsURLString"))
        XCTAssertTrue(guide.contains("shortcuts://create-shortcut"))
        XCTAssertTrue(guide.contains("AppleOnDeviceProvider.systemAvailability()"))
        XCTAssertTrue(guide.contains("Set Up Extensions"))
        XCTAssertTrue(guide.contains("Set Keeper TV Mode"))
        XCTAssertTrue(guide.contains("Get Next Keeper Meeting"))
        XCTAssertTrue(guide.contains("Save Keeper Meeting Notes"))
        for forbidden in ["App-Prefs:", "prefs:", "run-shortcut", "UIPasteboard", "MeetingHandoff", "KeeperTranscripts"] {
            XCTAssertFalse(guide.contains(forbidden), forbidden)
        }
    }

    func testSetupOpensOnlySettingsAndTheShortcutsEditorsWithoutMeetingData() throws {
        let settings = "app-settings:"
        XCTAssertEqual(SetupDestination.settings.url(settingsURL: settings)?.absoluteString, settings)
        XCTAssertEqual(SetupDestination.create.url(settingsURL: settings)?.absoluteString, "shortcuts://create-shortcut")
        XCTAssertEqual(SetupDestination.shortcuts.url(settingsURL: settings)?.absoluteString, "shortcuts://")
    }

    func testSetupReturnsToTheRightPageAndExplainsThePhonesOwnMenu() {
        XCTAssertEqual(NotesSetupStep.shortcut.next(installer: true), .schedule)
        XCTAssertEqual(NotesSetupStep.schedule.previous(installer: true), .shortcut)
        XCTAssertEqual(NotesSetupStep.shortcut.next(installer: false), .condition)
        XCTAssertEqual(NotesSetupStep.schedule.previous(installer: false), .save)
        XCTAssertEqual(NotesSetupStep.accountMenu(major: 26), "Apple Intelligence & Siri")
        XCTAssertEqual(NotesSetupStep.accountMenu(major: 27), "Siri")
        XCTAssertEqual(NotesSetupStep.resume("", hasDraft: false), .account)
        XCTAssertEqual(NotesSetupStep.resume("missing", hasDraft: false), .account)
        XCTAssertEqual(NotesSetupStep.resume("", hasDraft: true), .access)
        XCTAssertNil(NotesSetupStep.account.previous)
        XCTAssertNil(NotesSetupStep.access.next)
        XCTAssertEqual(NotesSetupStep.allCases.map(\.number), [1, 2, 2, 2, 2, 3, 4])
        for page in NotesSetupStep.allCases {
            XCTAssertEqual(NotesSetupStep.resume(page.rawValue, hasDraft: true), page)
            if let next = page.next { XCTAssertEqual(next.previous, page) }
        }
    }

    func testLatestConversationSkipsEmptySummaryDaysWithThePrivacyCheckedReader() throws {
        let screen = try app("RecentConversations.swift")
        let fallback = try XCTUnwrap(screen.components(separatedBy: "for day in olderDays {").dropFirst().first)
        let loop = try XCTUnwrap(fallback.components(separatedBy: "result.append(group)").first)
        XCTAssertTrue(screen.contains("let saved = try await store.conversationDays()"))
        XCTAssertTrue(screen.contains("store.updates(includeStatus: false, on: earlierDay)"))
        XCTAssertFalse(screen.contains("store.daysWithSummaries()"))
        XCTAssertTrue(screen.contains("allowsUnmarkedPreview()"))
        XCTAssertTrue(screen.contains("privacy.handoffRevision() == revision"))
        XCTAssertTrue(screen.contains("index: index, privacy: privacy.marks,"))
        XCTAssertTrue(screen.contains("archiveGeneration: privacy.archiveGeneration, requiresTrustedDates: true"))
        XCTAssertTrue(screen.contains("partial.current != nil"))
        XCTAssertTrue(screen.contains("KeeperMedia.protectedDataChanges == changes"))
        XCTAssertTrue(loop.contains("guard !Task.isCancelled, read == key else { return }"))
        XCTAssertTrue(loop.contains("try await reader.recent(on: day)"))
        XCTAssertTrue(loop.contains("guard !conversations.isEmpty else { continue }"))
    }

    func testAnOpenConversationFollowsItsPassageAsEarlierClipsArrive() throws {
        let screen = try app("RecentConversations.swift")
        XCTAssertTrue(screen.contains("MeetingRoute(day: row.day, anchor: anchor)"))
        XCTAssertTrue(screen.contains("reader.conversation(on: route.day, containing: route.anchor)"))
        XCTAssertTrue(screen.contains("reader.opening(snapshot, containing: route.anchor)"))
        let detail = try XCTUnwrap(screen.components(separatedBy: "struct MeetingDetail: View").last)
        let opening = try XCTUnwrap(detail.range(of: "let initial = try? await Meetings.opening"))
        let updates = try XCTUnwrap(detail.range(of: "store.updates(includeStatus: false, on: route.day)"))
        XCTAssertLessThan(opening.lowerBound, updates.lowerBound)
        XCTAssertFalse(detail.contains("reader.recent(on: route.day)"))
    }

    func testBothTimelineAndDetailWakeWhenThePrivacyCheckFinishesWithoutANewClip() throws {
        let screen = try app("RecentConversations.swift")
        XCTAssertEqual(screen.components(separatedBy: "ready: automation.media?.privacyReadyRevision ?? -1").count - 1, 2)
        XCTAssertTrue(screen.contains("guard await privacy.marks.unavailable() == nil else { throw HandoffRefusal.stale }"))
        XCTAssertTrue(screen.contains("excerpt = fresh"))
        XCTAssertTrue(screen.contains("let fresh = try? await Meetings.opening(store: store, route: route"))
        XCTAssertTrue(screen.contains("let fresh = try? await Meetings.preview(store: store, day: day, index: index)"))
    }

    func testPhoneCanProcessNewSpeechWithoutAChargerOrAnOpenTab() throws {
        let app = try app("PendantKeeperApp.swift")
        let automation = try self.app("KeeperAutomation.swift")
        let worker = try self.app("KeeperAutoTranscription.swift")
        XCTAssertTrue(automation.contains("request.requiresExternalPower = false"))
        XCTAssertTrue(automation.contains("request.requiresNetworkConnectivity = false"))
        XCTAssertTrue(automation.contains("scheduler.register(forTaskWithIdentifier: recentID"))
        XCTAssertTrue(automation.contains("try await automation.onRecentProcessing("))
        XCTAssertTrue(automation.contains("try requestRecent(earliest)"))
        XCTAssertTrue(app.contains("automation.updateRecentWork("))
        XCTAssertTrue(app.contains("speechObserver = RecentSpeechObserver("))
        XCTAssertFalse(app.contains(".onChange(of: RecentWork("))
        XCTAssertTrue(automation.contains("mayStartClip: { self.canReadRecent(engine) }"))
        XCTAssertTrue(automation.contains("case .betweenClips:"))
        XCTAssertTrue(automation.contains("job.strategy = .fail"))
        XCTAssertTrue(automation.contains("job.expirationHandler ="))
        XCTAssertTrue(automation.contains("job.progress.completedUnitCount"))
        // iOS shows "Task failed" for a run that stands still or is reported unsuccessful.
        XCTAssertTrue(automation.contains("delivered.setTaskCompleted(success: end.success)"))
        XCTAssertTrue(automation.contains("else if access == .betweenClips { waitForSync(engine) }"))
        XCTAssertTrue(automation.contains("failed: pass.failed,"))
        XCTAssertTrue(automation.contains("outOfSpace: pass.outOfSpace,"))
        XCTAssertTrue(automation.contains("engine.diskFull || engine.ioFaulted || engine.journalProblem != nil"))
        XCTAssertTrue(worker.contains("outOfSpace: await queue.isWaitingForSpace())"))
        XCTAssertTrue(automation.contains("case .ready: catchUp.syncEnded()"))
        XCTAssertTrue(app.contains("automation.stopRecentWork(.paused(.locked))"))
        XCTAssertTrue(automation.contains("automation.catchUp.register("))
        XCTAssertTrue(automation.contains("await automation.useRefreshTime(engine: engine"))
        XCTAssertTrue(automation.contains("automation.extendRecentJob(engine: engine"))
        XCTAssertTrue(automation.contains("budget.rearmShort()"))
        XCTAssertTrue(automation.contains("engine.checkAfterSpeech(id: id)"))
        XCTAssertTrue(automation.contains("completion.expireSpeechSync(engine: engine)"))
        XCTAssertTrue(worker.contains("chargingPrioritySince: recentSince == nil ? hour : nil"))
        let today = try self.app("RecentConversations.swift")
        XCTAssertTrue(today.contains("Start a longer run (optional)"))
        XCTAssertTrue(today.contains(".disabled(access != .ready)"))
        XCTAssertTrue(today.contains("guard automation.speechAccess(engine) == .ready else { return }"))
        XCTAssertFalse(today.contains("Resume transcription"))
        XCTAssertTrue(today.contains("guard !Task.isCancelled, read == key else { return }"))
        XCTAssertTrue(today.contains("preview = key"))
        XCTAssertTrue(automation.contains("if speechRefresh === completion"))
        XCTAssertTrue(automation.contains("self.lastBackgroundSave = Date()"))
        XCTAssertTrue(try self.app("RecentConversations.swift").contains("automation.catchUp.start(queued: queued)"))
        XCTAssertFalse(automation.contains("catchUp.start("))
        XCTAssertTrue(app.contains("engine.onNewAudioArchived = automation.queueRecentWake"))
        XCTAssertTrue(automation.contains("case .retryLater: retryBlockedWake(engine)"))
        XCTAssertTrue(automation.contains("request.earliestBeginDate = earliest"))
        XCTAssertTrue(automation.contains("case .pause: return"))
        XCTAssertTrue(automation.contains("background.begin(expiration:"))
        XCTAssertTrue(automation.contains("defer { background.end() }"))
        XCTAssertTrue(worker.contains("olderLimit:"))
        XCTAssertFalse(worker.contains("-4 * 3600"))
        XCTAssertTrue(automation.contains("try await cards.run(until:"))
        XCTAssertTrue(automation.contains("try await todos.run(until:"))
        for file in ["Info.plist", "Info-Provisioning.plist", "Info-iCloud.plist"] {
            let data = Data(try self.app(file).utf8)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let ids = try XCTUnwrap(plist?["BGTaskSchedulerPermittedIdentifiers"] as? [String])
            XCTAssertTrue(ids.contains("com.tinatsntx.pendantkeeper.recent"), file)
            XCTAssertTrue(ids.contains("com.tinatsntx.pendantkeeper.idlesync"), file)
            let modes = try XCTUnwrap(plist?["UIBackgroundModes"] as? [String])
            XCTAssertTrue(modes.contains("processing") && modes.contains("bluetooth-central"), file)
            XCTAssertTrue(ids.contains("$(PRODUCT_BUNDLE_IDENTIFIER).speech.catchup"), file)
        }
    }
}
