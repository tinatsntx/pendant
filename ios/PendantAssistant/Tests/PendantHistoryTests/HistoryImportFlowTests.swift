#if canImport(SQLite3)
import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// Running an import of a chosen folder and saying how it went (phase 6a-2, docs/keeper-ai-design.md §21), on synthetic
// exports: the folder's access is held for the whole import and ended on every path, an import stops between days
// when its task is cancelled and keeps what it saved, and the summary gives actual counts and no text. macOS only
// (SQLite3), as for the store.

/// Counts the access calls `HistoryImportRun` makes.
private final class AccessCounter: HistoryFolderAccess, @unchecked Sendable {
    private let lock = NSLock()
    private let grants: Bool
    private var began = 0
    private var ended = 0
    private var open = 0
    /// The most accesses open at once.
    private var peak = 0

    init(grants: Bool = true) { self.grants = grants }

    func begin() -> Bool {
        lock.withLock {
            began += 1
            if grants {
                open += 1
                peak = max(peak, open)
            }
        }
        return grants
    }

    func end() {
        lock.withLock {
            ended += 1
            open -= 1
        }
    }

    var counts: (began: Int, ended: Int, open: Int, peak: Int) { lock.withLock { (began, ended, open, peak) } }
}

/// A store in its own support folder, with the standard synthetic export.
private struct ImportRig {
    let temp = TemporaryFolder()
    let support: URL
    let store: LimitlessHistoryStore

    init() {
        support = temp.url.appendingPathComponent("Support", isDirectory: true)
        store = LimitlessHistoryStore(support: support)
    }
}

private struct Planted: Error {}

@Suite struct HistoryImportRunTests {
    @Test func accessIsHeldForTheWholeImportAndEndedAfter() async throws {
        let rig = ImportRig()
        let export = try standardExport(in: rig.temp)
        let access = AccessCounter()
        let store = rig.store
        let outcome = await HistoryImportRun.run(folder: export.root, access: access) { url in
            // Still open while the store reads the folder.
            #expect(access.counts.open == 1)
            return try await store.importFolder(at: url)
        }
        guard case .finished(let report) = outcome else {
            Issue.record("expected a report, got \(outcome)")
            return
        }
        #expect(report.state == .complete)
        let counts = access.counts
        #expect(counts.began == 1 && counts.ended == 1 && counts.open == 0)
    }

    @Test func accessIsEndedWhenTheImportFails() async {
        for error in [HistoryFolderError.notAnExport, HistoryStoreError.full, Planted()] as [any Error] {
            let access = AccessCounter()
            let outcome = await HistoryImportRun.run(folder: URL(fileURLWithPath: "/synthetic/export"), access: access) { _ in
                throw error
            }
            guard case .refused = outcome else {
                Issue.record("expected a refusal for \(error)")
                continue
            }
            let counts = access.counts
            #expect(counts.began == 1 && counts.ended == 1 && counts.open == 0)
        }
    }

    @Test func nothingStartsOnceCancelled() async {
        let access = AccessCounter()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await HistoryImportRun.run(folder: URL(fileURLWithPath: "/synthetic/export"), access: access) { _ in
                Issue.record("the import must not start once cancelled")
                throw Planted()
            }
        }
        #expect(await task.value == .refused(.notStarted))
        #expect(access.counts.began == 0 && access.counts.ended == 0)
    }

    @Test func withoutAScopeNothingIsEndedAndAnUnopenableFolderIsAnAccessProblem() async {
        let access = AccessCounter(grants: false)
        let outcome = await HistoryImportRun.run(folder: URL(fileURLWithPath: "/synthetic/export"), access: access) { _ in
            throw HistoryFolderError.unreadable
        }
        #expect(outcome == .refused(.noAccess))
        #expect(access.counts.began == 1 && access.counts.ended == 0)
    }

    @Test func errorsMeanWhatTheOwnerCanDo() {
        #expect(HistoryImportRun.refusal(for: HistoryFolderError.notAFolder, scoped: true) == .notAFolder)
        #expect(HistoryImportRun.refusal(for: HistoryFolderError.notAFolder, scoped: false) == .noAccess)
        #expect(HistoryImportRun.refusal(for: HistoryFolderError.unreadable, scoped: true) == .unreadable)
        #expect(HistoryImportRun.refusal(for: HistoryFolderError.notAnExport, scoped: false) == .notAnExport)
        #expect(HistoryImportRun.refusal(for: HistoryFolderError.tooManyDays, scoped: true) == .tooManyDays)
        #expect(HistoryImportRun.refusal(for: HistoryStoreError.full, scoped: true) == .storeFull)
        #expect(HistoryImportRun.refusal(for: HistoryStoreError.unavailable("locked"), scoped: true) == .storeUnavailable)
        #expect(HistoryImportRun.refusal(for: HistoryStoreError.folderInsideHistory, scoped: true) == .insideHistory)
        #expect(HistoryImportRun.refusal(for: CancellationError(), scoped: true) == .notStarted)
        #expect(HistoryImportRun.refusal(for: Planted(), scoped: true) == .storeUnavailable)
    }

    @Test func aCancelledImportStopsBetweenDaysAndKeepsWhatItSaved() async throws {
        let rig = ImportRig()
        let export = try standardExport(in: rig.temp)
        // Cancel the import's own task as its first day is saved, as Stop, a lock or the end of background time does.
        await rig.store.setCheckpoint { step in
            if step == "history.day.commit" { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let access = AccessCounter()
        let store = rig.store
        // Its own task, as in the app, so only the import is cancelled.
        let outcome = await Task {
            await HistoryImportRun.run(folder: export.root, access: access) { url in
                try await store.importFolder(at: url)
            }
        }.value
        guard case .finished(let report) = outcome else {
            Issue.record("expected a report, got \(outcome)")
            return
        }
        #expect(report.state == .cancelled)
        #expect(report.daysRead == 1 && report.daysSaved == 1)
        #expect(report.entriesAdded == 3)
        #expect(access.counts.ended == 1 && access.counts.open == 0)
        await rig.store.setCheckpoint { _ in }
        #expect(try await rig.store.dayNames(timeZone: chicago) == ["2026-10-01"])
        #expect(try await rig.store.imports().first?.state == .cancelled)

        // Importing again finishes the job and adds nothing twice.
        let again = try await rig.store.importFolder(at: export.root)
        #expect(again.state == .complete)
        #expect(again.entriesAdded == 2 && again.entriesUnchanged == 3)
        #expect(try await rig.store.counts().entries == 5)
    }

    @Test func importsOfOneStoreNeverInterleave() async throws {
        let rig = ImportRig()
        let one = try standardExport(in: rig.temp, name: "export-one")
        let two = try standardExport(in: rig.temp, name: "export-two")
        let store = rig.store
        async let first = store.importFolder(at: one.root)
        async let second = store.importFolder(at: two.root)
        let reports = try await [first, second]
        // The store's actor runs one import at a time: one added everything, the other found it all unchanged.
        #expect(reports.map(\.entriesAdded).sorted() == [0, 5])
        #expect(reports.map(\.entriesUnchanged).sorted() == [0, 5])
        #expect(try await store.counts().entries == 5)
    }
}

@Suite struct HistoryImportSummaryTests {
    private func report(_ state: HistoryImportState) -> HistoryImportReport {
        HistoryImportReport(id: "synthetic", started: Date(timeIntervalSince1970: 0), state: state)
    }

    @Test func aFinishedImportGivesItsActualCountsWithUnchangedItems() async throws {
        let rig = ImportRig()
        let export = try standardExport(in: rig.temp)
        _ = try await rig.store.importFolder(at: export.root)
        let again = try await rig.store.importFolder(at: export.root)
        let summary = HistoryImportSummary(report: again)
        #expect(summary.title == "Import finished")
        #expect(summary.tone == .done)
        #expect(summary.counts == ["3 days read, 3 saved.", "Entries: 0 new, 0 updated, 5 unchanged.",
                                   "Audio files: 0 new, 1 unchanged; 1 time window had no audio."])
        #expect(summary.problems == ["2026-10-03: " + HistoryImportSummary.sentence(.dayIncomplete)])
        #expect(summary.advice == nil)
    }

    @Test func unfinishedDaysDoNotPromiseThatSkippedEntriesWereSaved() {
        let day = "2026-10-03"
        for reason in [HistoryProblem.Kind.dayNotSaved, .dayAlreadyComplete] {
            var result = report(reason == .dayNotSaved ? .stopped : .complete)
            result.problems = [HistoryProblem(.dayIncomplete, day: day), HistoryProblem(.dayTruncated, day: day),
                               HistoryProblem(.lifelogTruncated, day: day), HistoryProblem(reason, day: day)]
            let summary = HistoryImportSummary(report: result)
            #expect(summary.problems.contains(day + ": " + HistoryImportSummary.sentence(reason)))
            #expect(!summary.problems.contains { $0.contains("were saved") })
        }
    }

    @Test func anEmptyWindowAndARejectedDayHaveDifferentExplanations() {
        var empty = report(.complete)
        empty.daysRead = 1
        empty.emptyWindows = 4
        let summary = HistoryImportSummary(report: empty)
        #expect(summary.counts.first == "1 day read, 0 saved, 1 with nothing to save.")
        #expect(summary.tone == .done)
        var rejected = report(.partial)
        rejected.daysRead = 1
        rejected.problems = [HistoryProblem(.pageMissing, day: "2026-10-03")]
        let gaps = HistoryImportSummary(report: rejected)
        #expect(gaps.counts.first == "1 day read, 0 saved, 1 not saved.")
        #expect(gaps.advice?.contains("No days were saved") == true)
    }

    @Test func unsavedDaysAreNeverCountedAsSaved() {
        var stopped = report(.stopped)
        stopped.stopReason = .full
        stopped.daysRead = 3
        stopped.daysSaved = 2
        stopped.problems = [HistoryProblem(.dayNotSaved, day: "2026-10-03")]
        let summary = HistoryImportSummary(report: stopped)
        #expect(summary.title == "Import stopped: iPhone storage is full")
        #expect(summary.tone == .stopped)
        #expect(summary.counts.first == "3 days read, 2 saved, 1 not saved.")
        #expect(summary.problems == ["2026-10-03: This day wasn't saved."])
        #expect(summary.advice?.contains("later days weren't saved") == true)
    }

    @Test func aStoppedImportSaysWhyAndThatSavedDaysAreKept() {
        var cancelled = report(.cancelled)
        cancelled.daysRead = 1
        cancelled.daysSaved = 1
        #expect(HistoryImportSummary(report: cancelled, stopCause: .owner).title == "Import stopped")
        #expect(HistoryImportSummary(report: cancelled, stopCause: .locked).title == "Import stopped when the iPhone locked")
        #expect(HistoryImportSummary(report: cancelled, stopCause: .background).title == "Import stopped when Keeper left the screen")
        #expect(HistoryImportSummary(report: cancelled).advice?.hasPrefix("Days saved before it stopped are kept") == true)
        let interrupted = HistoryImportSummary(report: report(.interrupted))
        #expect(interrupted.title == "Last import was interrupted")
        #expect(interrupted.counts.isEmpty)
        #expect(HistoryImportSummary(report: report(.running)).counts.isEmpty)
        #expect(interrupted.tone == .stopped)
        var unavailable = report(.stopped)
        unavailable.stopReason = .unavailable
        #expect(HistoryImportSummary(report: unavailable).title == "Import stopped: Keeper couldn't save")
    }

    @Test func gapsListMaterialProblemsFirstAndCapTheList() {
        var partial = report(.partial)
        partial.problems = [HistoryProblem(.dayIncomplete, day: "2026-10-03")]
            + (1...14).map { HistoryProblem(.pageHashMismatch, day: String(format: "2026-09-%02d", $0)) }
            + [HistoryProblem(.lifelogUnusable, day: "2026-10-01", count: 4)]
        let summary = HistoryImportSummary(report: partial)
        #expect(summary.title == "Import finished with gaps")
        #expect(summary.tone == .gaps)
        #expect(summary.problems.count == HistoryImportSummary.problemLines + 1)
        #expect(summary.problems.first == "2026-09-01: " + HistoryImportSummary.sentence(.pageHashMismatch))
        #expect(summary.problems.last == "And 4 more.")
        #expect(!summary.problems.contains { $0.hasPrefix("2026-10-03") }, "informational lines come last")
        var few = report(.partial)
        few.problems = [HistoryProblem(.lifelogUnusable, day: "2026-10-01", count: 4)]
        let short = HistoryImportSummary(report: few)
        #expect(short.problems == ["2026-10-01: " + HistoryImportSummary.sentence(.lifelogUnusable) + " (4)"])
    }

    @Test func aRefusalSaysWhatToDoAndCountsNothing() {
        let access = HistoryImportSummary(outcome: .refused(.noAccess))
        #expect(access.title == "No access to that folder")
        #expect(access.tone == .problem)
        #expect(access.counts.isEmpty && access.problems.isEmpty)
        #expect(access.advice == HistoryImportRefusal.noAccess.message)
        #expect(HistoryImportSummary(refusal: .notStarted).title == "Import didn't start")
        #expect(HistoryImportSummary(refusal: .notAnExport).title == "Nothing was imported")
    }

    @Test func noSummaryHoldsTextFromTheExport() async throws {
        let rig = ImportRig()
        let export = try standardExport(in: rig.temp)
        let report = try await rig.store.importFolder(at: export.root)
        let summary = HistoryImportSummary(report: report)
        let shown = ([summary.title, summary.advice ?? ""] + summary.counts + summary.problems).joined(separator: "\n")
        for words in ["purple", "kite", "Synthetic standup", "Speaker A", "noodles", "ll-a", export.root.lastPathComponent] {
            #expect(!shown.contains(words), "the summary shows \(words)")
        }
        var every: [String] = []
        for refusal in [HistoryImportRefusal.noAccess, .notAFolder, .notAnExport, .unreadable, .tooManyDays, .insideHistory,
                        .storeFull, .storeUnavailable, .notStarted, .pickerFailed] {
            every.append(refusal.message)
        }
        #expect(!every.joined().contains("/"), "no refusal names a path")
    }
}
#endif
