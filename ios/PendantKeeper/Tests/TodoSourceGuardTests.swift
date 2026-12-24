import Foundation
import XCTest

/// Regression guards on Keeper's to-do adapter and charging step (phase 4a-1), which cannot be compiled or run
/// on Linux. They read the source and fail if the to-dos stop using the on-device adapters only, reach the
/// network, gain a copy or share path while export is off (#32), add a background task or a notification, stop
/// running after the conversation cards, or stop removing undecided suggestions after a Private mark's write.
final class TodoSourceGuardTests: XCTestCase {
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

    /// The adapter routes feature `.reminders` through the built-in, on-device adapters only, never the network
    /// adapters, and offers no copy, share or notification.
    func testTheToDosUseTheOnDeviceAdaptersOnlyAndShareNothing() throws {
        let todos = AskSourceGuardTests.strip(try source("KeeperTodos.swift"))
        XCTAssertTrue(todos.contains("ModelRegistry(catalog: catalog, factories: ModelRegistry.builtInFactories)"))
        XCTAssertTrue(todos.contains("OnDeviceTodoModel(router: ModelRouter(registry: registry, state: RoutingState(policies: [.reminders: .onDeviceOnly])))"))
        for forbidden in ["AIServices", ".registry()", "PendantModelsTransport", "URLSession", "allowCloud", "allowHomeNetwork",
                          "UIPasteboard", "ShareLink", "UIActivityViewController", "HandoffComposer", "UNUserNotification",
                          "UserNotifications", "BGTaskScheduler", "BGProcessingTaskRequest", "http://", "https://",
                          "ConversationActivity.shared", "DailySummarizer", "NSLog", "print("] {
            XCTAssertFalse(todos.contains(forbidden), "KeeperTodos names \(forbidden)")
        }
    }

    /// The charging run pulls to-dos after the conversation cards and before it reports transcription's error,
    /// through the same charging request, adding no task identifier of its own.
    func testTheToDoStepRunsAfterTheCardsWithTheSameChargingRequest() throws {
        let automation = try source("KeeperAutomation.swift")
        let charging = section(automation, from: "func onChargingProcessing(", to: "\n    }\n")
        let cards = offset(of: "await writeConversationCards(engine: engine, deadline: deadline, afterTranscription: transcription)", in: charging)
        let todos = offset(of: "await pullTodos(engine: engine, deadline: deadline, afterTranscription: transcription)", in: charging)
        XCTAssertGreaterThan(todos, cards)
        XCTAssertLessThan(todos, offset(of: "if let transcription { throw transcription }", in: charging))
        // The archive-open failure still asks for a charging run before anything else, so to-do work waiting
        // behind it is not lost.
        XCTAssertLessThan(offset(of: "do { try requestCharging(nil) }", in: charging), cards)
        let pull = section(automation, from: "private func pullTodos(", to: "\n    }\n")
        XCTAssertTrue(pull.contains("requestCharging: { try self.requestCharging(nil) })"))
        // User-initiated speech and idle Bluetooth catch-up are independent of the charging job.
        XCTAssertEqual(occurrences(of: "register(forTaskWithIdentifier:", in: automation), 6)
        XCTAssertEqual(occurrences(of: "register(forTaskWithIdentifier: idleSyncID", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGContinuedProcessingTaskRequest(identifier:", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier:", in: automation), 4)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: idleSyncID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: processingID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "BGProcessingTaskRequest(identifier: self.recentID)", in: automation), 1)
        XCTAssertEqual(occurrences(of: "request.requiresExternalPower = true", in: automation), 2)
        let step = section(try source("KeeperTodos.swift"), from: "static func chargeStep(", to: "\n    }\n")
        XCTAssertTrue(step.contains("isSyncBatchRunning: { await MainActor.run { engine.isBusy } }"))
        XCTAssertTrue(step.contains("TodoChargeRun.perform("))
        // Review round 1, C10: the run gets the step's progress, so a run that stored something resets the count.
        XCTAssertTrue(step.contains("model: onDevice, progress: progress,"))
        XCTAssertTrue(step.contains("run: { progress in\n            let running = generator(progress)"))
        XCTAssertTrue(try source("KeeperTodos.swift").contains("private static let retriesKey = \"keeper.todos.retries.v1\""))
    }

    /// Saving a mark that makes something Private removes the undecided to-do suggestions it makes Private, once
    /// the mark is written; clearing a mark removes nothing.
    func testSavingAPrivateMarkRemovesItsSuggestionsAfterTheWrite() throws {
        let handoff = try source("KeeperHandoff.swift")
        let change = section(handoff, from: "private func changeMark(", to: "\n    }\n")
        let write = offset(of: "let failure = await Self.write(edit, to: library)", in: change)
        let remove = offset(of: "if covers { KeeperTodos.removeSuggestionsNowPrivate() }", in: change)
        XCTAssertGreaterThan(write, 0)
        XCTAssertGreaterThan(remove, write)
        XCTAssertEqual(occurrences(of: "removeSuggestionsNowPrivate()", in: handoff), 1)
    }

    /// The removal runs off the main actor, refreshes the privacy index before it judges the marks, creates no
    /// store, and logs only a fixed message in the to-dos category.
    func testTheRemovalRunsDetachedAndLogsNoText() throws {
        let body = section(try source("KeeperTodos.swift"), from: "nonisolated static func removeSuggestionsNowPrivate()", to: "\n    }\n")
        let detached = offset(of: "Task.detached(", in: body)
        let exists = offset(of: "guard FileManager.default.fileExists(atPath: store.url.path) else { return }", in: body)
        let refresh = offset(of: "if await marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }", in: body)
        let remove = offset(of: "try await TodoPrivacy.removeSuggestionsNowPrivate(from: store, marks: marks)", in: body)
        XCTAssertLessThan(detached, exists)
        XCTAssertLessThan(exists, refresh)
        XCTAssertLessThan(refresh, remove)
        XCTAssertEqual(occurrences(of: "AILog.notice(", in: body), 1)
        XCTAssertEqual(occurrences(of: "AILog.notice(.todos, \"to-dos could not drop Private suggestions\"", in: body), 1)
        for forbidden in ["NSLog", "print(", "os_log", "Logger(", "localizedDescription", "\\("] {
            XCTAssertFalse(body.contains(forbidden), "The removal logs \(forbidden)")
        }
    }
}
