import Foundation
import XCTest

/// Regression guards on Keeper's recap adapter, charging step and catch-up (phase 4b-1), which cannot be compiled or
/// run on Linux. They read the source and fail if recaps and scheduled prompts stop using the on-device adapters only,
/// reach the network, gain a copy, share or notification path, add a background task or request of their own, stop
/// queueing the next run first in every charging wake, stop running after the to-dos, stop catching up in the
/// foreground, or stop removing their text after a Private mark's write.
final class RecapSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func section(_ text: String, from start: String, to end: String,
                         file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let lower = text.range(of: start) else {
            XCTFail("Missing \(start)", file: file, line: line)
            return ""
        }
        guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else {
            XCTFail("Missing \(end) after \(start)", file: file, line: line)
            return ""
        }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    private func offset(of needle: String, in text: String, file: StaticString = #filePath, line: UInt = #line) -> Int {
        guard let range = text.range(of: needle) else {
            XCTFail("Missing \(needle)", file: file, line: line)
            return -1
        }
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// The adapter routes feature `.suggestions` through the built-in, on-device adapters only, never the network
    /// adapters, and offers no copy, share, notification or background task of its own.
    func testRecapsUseTheOnDeviceAdaptersOnlyAndShareNothing() throws {
        let recaps = AskSourceGuardTests.strip(try source("KeeperRecaps.swift"))
        XCTAssertTrue(recaps.contains("ModelRegistry(catalog: catalog, factories: ModelRegistry.builtInFactories)"))
        XCTAssertTrue(recaps.contains("OnDeviceRecapModel(router: ModelRouter(registry: registry, state: RoutingState(policies: [.suggestions: .onDeviceOnly])),"))
        for forbidden in ["AIServices", ".registry()", "PendantModelsTransport", "URLSession", "allowCloud", "allowHomeNetwork",
                          "UIPasteboard", "ShareLink", "UIActivityViewController", "HandoffComposer", "UNUserNotification",
                          "UserNotifications", "BGTaskScheduler", "BGProcessingTaskRequest", "http://", "https://",
                          "ConversationActivity.shared", "DailySummarizer", "dailyNote", "NSLog", "print(", "Logger("] {
            XCTAssertFalse(recaps.contains(forbidden), "KeeperRecaps names \(forbidden)")
        }
    }

    /// A wake can consume the request while iOS is answering the lookup. Reusing that snapshot
    /// would leave the next run unqueued, even on retry.
    func testAChargingWakeInvalidatesAnOutstandingRecapLookup() throws {
        let automation = try source("KeeperAutomation.swift")
        let wake = section(automation, from: "scheduler.register(forTaskWithIdentifier: processingID", to: "let completion = TaskCompletion(task)")
        XCTAssertTrue(wake.contains("self.processingWake &+= 1"))
        let submit = section(automation, from: "func submitRecapChargingRequest(earliest: Date) async {", to: "\n    }\n")
        let lookup = offset(of: "await BGTaskScheduler.shared.pendingTaskRequests()", in: submit)
        XCTAssertLessThan(offset(of: "let wake = processingWake", in: submit), lookup)
        let check = offset(of: "if wake == processingWake, !processingQueued, let queued = pending.first", in: submit)
        XCTAssertGreaterThan(check, lookup)
        XCTAssertLessThan(check, offset(of: "queuedEarliest = queued.earliestBeginDate", in: submit))
        XCTAssertLessThan(offset(of: "queuedEarliest = queued.earliestBeginDate", in: submit),
                          offset(of: "try submitChargingRequest(earliest: earliest)", in: submit))
    }

    /// Every charging wake first queues the next recap run, before any transcription work; the recap step runs after
    /// the to-dos and before the wake reports transcription's error, through the same charging request, adding no
    /// task identifier or request of its own.
    func testEveryWakeQueuesTheNextRunFirstAndRecapsRunAfterTheToDos() throws {
        let automation = try source("KeeperAutomation.swift")
        let charging = section(automation, from: "func onChargingProcessing(", to: "\n    }\n")
        let queue = offset(of: "await KeeperRecapsService.shared.queueNextRun()", in: charging)
        XCTAssertLessThan(queue, offset(of: "engine.archiveForProcessing()", in: charging))
        let todos = offset(of: "await pullTodos(engine: engine, deadline: deadline, afterTranscription: transcription)", in: charging)
        let recaps = offset(of: "await writeRecaps(engine: engine, deadline: deadline, afterTranscription: transcription)", in: charging)
        XCTAssertGreaterThan(recaps, todos)
        XCTAssertLessThan(recaps, offset(of: "if let transcription { throw transcription }", in: charging))
        let write = section(automation, from: "private func writeRecaps(", to: "\n    }\n")
        XCTAssertTrue(write.contains("queueNext: { await KeeperRecapsService.shared.queueNextRun() },"))
        XCTAssertTrue(write.contains("requestCharging: { try self.requestCharging(nil) })"))
        XCTAssertGreaterThan(offset(of: "KeeperRecapsService.shared.changed(made)", in: write),
                             offset(of: "await KeeperRecaps.chargeStep(", in: write))
        // User-initiated speech and idle Bluetooth catch-up are independent of the charging job.
        XCTAssertEqual(occurrences(of: "register(forTaskWithIdentifier:", in: automation), 6)
        XCTAssertEqual(occurrences(of: "register(forTaskWithIdentifier: idleSyncID", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGContinuedProcessingTaskRequest(identifier:", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier:", in: automation), 4)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: idleSyncID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: processingID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: self.recentID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "request.requiresExternalPower = true", in: automation), 2)
        // The recap's request goes through the one gate, which never pushes back a request that may start sooner.
        let submit = section(automation, from: "func submitRecapChargingRequest(earliest: Date) async {", to: "\n    }\n")
        XCTAssertTrue(submit.contains("do { try submitChargingRequest(earliest: earliest) }"))
        XCTAssertFalse(submit.contains("BGTaskScheduler.shared.submit("))
        XCTAssertFalse(submit.contains("cancel"))
        let step = section(try source("KeeperRecaps.swift"), from: "static func chargeStep(", to: "\n    }\n")
        XCTAssertTrue(step.contains("isSyncBatchRunning: { await MainActor.run { engine.isBusy } }"))
        XCTAssertTrue(step.contains("RecapChargeRun.perform("))
        XCTAssertTrue(step.contains("running.run(until: deadline, trigger: .wake)"))
        XCTAssertTrue(step.contains("background: true"))
        XCTAssertTrue(try source("KeeperRecaps.swift").contains("private static let retriesKey = \"keeper.recaps.retries.v1\""))
    }

    /// At launch the recap's queue goes through `IPhoneAutomation`; in the foreground, with the library open and no
    /// sync batch running, missed runs are caught up with the open trigger, never announced.
    func testLaunchWiresTheQueueAndTheForegroundCatchesUp() throws {
        let app = try source("PendantKeeperApp.swift")
        XCTAssertEqual(occurrences(of: "KeeperRecapsService.shared.queueCharging = { [services] earliest in await services.submitRecapChargingRequest(earliest: earliest) }", in: app), 1)
        XCTAssertTrue(app.contains("guard scenePhase == .active, automation.media != nil, !engine.isBusy else { return }\n            await KeeperRecapsService.shared.catchUp(engine: engine)"))
        let recaps = try source("KeeperRecaps.swift")
        let catchUp = section(recaps, from: "static func catchUp(engine: SyncEngine) async -> RecapRunResult? {", to: "\n    }\n")
        XCTAssertTrue(catchUp.contains("trigger: .open"))
        XCTAssertTrue(catchUp.contains("background: false"))
        XCTAssertFalse(catchUp.contains("trigger: .wake"))
        // Locked wakes still queue the next run from the timings mirror, which holds no title or prompt.
        XCTAssertTrue(recaps.contains("JSONDecoder().decode([RecapTiming].self, from: data)"))
        XCTAssertFalse(recaps.contains("decode([RecapSchedule].self"))
    }

    /// Saving a mark that makes something Private removes the recap text it makes Private, once the mark is written;
    /// clearing a mark removes nothing.
    func testSavingAPrivateMarkRemovesRecapTextAfterTheWrite() throws {
        let handoff = try source("KeeperHandoff.swift")
        let change = section(handoff, from: "private func changeMark(", to: "\n    }\n")
        let write = offset(of: "let failure = await Self.write(edit, to: library)", in: change)
        let remove = offset(of: "if covers { KeeperRecaps.removeTextNowPrivate() }", in: change)
        XCTAssertGreaterThan(write, 0)
        XCTAssertGreaterThan(remove, write)
        XCTAssertEqual(occurrences(of: "removeTextNowPrivate()", in: handoff), 1)
    }

    /// The removal runs off the main actor, refreshes the privacy index before it judges the marks, creates no store,
    /// and logs only a fixed message in the recaps category.
    func testTheRemovalRunsDetachedAndLogsNoText() throws {
        let body = section(try source("KeeperRecaps.swift"), from: "nonisolated static func removeTextNowPrivate()", to: "\n    }\n")
        let detached = offset(of: "Task.detached(", in: body)
        let exists = offset(of: "guard FileManager.default.fileExists(atPath: store.url.path) else { return }", in: body)
        let refresh = offset(of: "if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }", in: body)
        let remove = offset(of: "try await RecapPrivacy.removeTextNowPrivate(from: store, marks: marks)", in: body)
        XCTAssertLessThan(detached, exists)
        XCTAssertLessThan(exists, refresh)
        XCTAssertLessThan(refresh, remove)
        XCTAssertEqual(occurrences(of: "AILog.notice(", in: body), 1)
        XCTAssertEqual(occurrences(of: "AILog.notice(.recaps, \"recaps could not drop Private text\"", in: body), 1)
        for forbidden in ["NSLog", "print(", "os_log", "Logger(", "localizedDescription", "\\("] {
            XCTAssertFalse(body.contains(forbidden), "The removal logs \(forbidden)")
        }
    }
}
