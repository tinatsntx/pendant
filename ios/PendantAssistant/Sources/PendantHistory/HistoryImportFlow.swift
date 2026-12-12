#if canImport(SQLite3)
import Foundation
import PendantModels

// Phase 6a-2 of the parity plan (docs/keeper-ai-design.md §21): running an import of a folder the owner chose in
// Files, and saying how it went in plain words from the store's text-free report. Apple platforms only, as the
// store is (SQLite3).

/// How an import ended, as the screens show it.
public enum HistoryImportOutcome: Sendable, Equatable {
    /// The store ran the import: its report, with counts and problem kinds only.
    case finished(HistoryImportReport)
    /// The import didn't run, or the folder couldn't be read at all. Nothing was changed.
    case refused(HistoryImportRefusal)
}

/// Access to a folder the owner chose in Files. The app's implementation starts and stops the URL's
/// security-scoped access; tests count the calls.
public protocol HistoryFolderAccess: Sendable {
    /// Starts access. False when iOS gave no scope to start; `end` is then not called.
    func begin() -> Bool
    /// Ends access started by `begin`.
    func end()
}

/// One import of a chosen folder, from access to outcome.
public enum HistoryImportRun {
    /// Imports `folder` with `importer` (the shared store's `importFolder(at:)` in the app), holding the folder's
    /// access for the whole import and ending it on every path: a report, a refusal, an error or cancellation.
    /// Nothing is started once the task is cancelled. The folder's URL is used for this import only: it is never
    /// kept, bookmarked or logged.
    public static func run(folder: URL, access: some HistoryFolderAccess,
                           importer: @Sendable (URL) async throws -> HistoryImportReport) async -> HistoryImportOutcome {
        if Task.isCancelled { return .refused(.notStarted) }
        let scoped = access.begin()
        defer { if scoped { access.end() } }
        if Task.isCancelled { return .refused(.notStarted) }
        do {
            return .finished(try await importer(folder))
        } catch {
            return .refused(refusal(for: error, scoped: scoped))
        }
    }

    /// What an error from the import means for the owner. Without a security scope, a folder that couldn't be
    /// opened is a missing permission.
    public static func refusal(for error: any Error, scoped: Bool) -> HistoryImportRefusal {
        if error is CancellationError { return .notStarted }
        if let folder = error as? HistoryFolderError {
            switch folder {
            case .notAFolder: return scoped ? .notAFolder : .noAccess
            case .unreadable: return scoped ? .unreadable : .noAccess
            case .notAnExport: return .notAnExport
            case .tooManyDays: return .tooManyDays
            }
        }
        if let store = error as? HistoryStoreError {
            switch store {
            case .full: return .storeFull
            case .unavailable: return .storeUnavailable
            case .folderInsideHistory: return .insideHistory
            }
        }
        return .storeUnavailable
    }
}

/// An import's result in Keeper's plain words: a title, the actual counts (unchanged items included), the problems
/// by day and what to do next. Built from the store's report, so it holds no text, title or speaker name.
public struct HistoryImportSummary: Sendable, Equatable {
    public enum Tone: String, Sendable, Equatable {
        /// Everything read was saved.
        case done
        /// Finished, with parts of the export left out.
        case gaps
        /// Stopped before the last day; days saved before are kept.
        case stopped
        /// Nothing was imported.
        case problem
    }

    /// The most problem lines listed; the rest are counted.
    public static let problemLines = 12

    public let title: String
    public let tone: Tone
    public let counts: [String]
    public let problems: [String]
    public let advice: String?

    public init(outcome: HistoryImportOutcome, stopCause: HistoryImportStopCause? = nil) {
        switch outcome {
        case .finished(let report): self.init(report: report, stopCause: stopCause)
        case .refused(let refusal): self.init(refusal: refusal)
        }
    }

    public init(refusal: HistoryImportRefusal) {
        title = switch refusal {
        case .noAccess: "No access to that folder"
        case .notStarted: "Import didn't start"
        default: "Nothing was imported"
        }
        tone = .problem
        counts = []
        problems = []
        advice = refusal.message
    }

    public init(report: HistoryImportReport, stopCause: HistoryImportStopCause? = nil) {
        let again = "Choose the folder again to finish; nothing is added twice."
        switch report.state {
        case .complete:
            title = "Import finished"
            tone = .done
            advice = nil
        case .partial:
            title = "Import finished with gaps"
            tone = .gaps
            advice = report.daysSaved == 0
                ? "No days were saved. Check the problems below before trying again."
                : "Keeper saved part of the export. Check the problems below for gaps."
        case .stopped:
            tone = .stopped
            if report.stopReason == .full {
                title = "Import stopped: iPhone storage is full"
                advice = "Days saved before it stopped are kept; later days weren't saved. Free some space, then choose the folder again to finish; nothing is added twice."
            } else {
                title = "Import stopped: Keeper couldn't save"
                advice = "Days saved before it stopped are kept; later days weren't saved. If the iPhone was locked, unlock it. " + again
            }
        case .cancelled:
            tone = .stopped
            title = switch stopCause {
            case .locked: "Import stopped when the iPhone locked"
            case .background: "Import stopped when Keeper left the screen"
            case .owner, nil: "Import stopped"
            }
            advice = "Days saved before it stopped are kept; later days weren't read. " + again
        case .interrupted:
            tone = .stopped
            title = "Last import was interrupted"
            advice = "Keeper closed before it recorded the final counts. Days already saved are still here. " + again
        case .running:
            tone = .stopped
            title = "An import is under way"
            advice = nil
        }
        // The store writes the totals only when the import finishes. The initial zeros are placeholders.
        counts = report.state == .running || report.state == .interrupted ? [] : Self.counts(report)
        problems = Self.problemLines(report.problems)
    }

    static func counts(_ report: HistoryImportReport) -> [String] {
        var lines: [String] = []
        let unsaved = max(report.daysRead - report.daysSaved, 0)
        var days = "\(plural(report.daysRead, "day")) read, \(report.daysSaved) saved"
        if unsaved > 0 {
            days += report.state == .complete ? ", \(unsaved) with nothing to save" : ", \(unsaved) not saved"
        }
        lines.append(days + ".")
        var entries = "Entries: \(report.entriesAdded) new, \(report.entriesChanged) updated, \(report.entriesUnchanged) unchanged"
        if report.entriesRemoved > 0 {
            entries += ", \(report.entriesRemoved) removed because the finished day no longer lists them"
        }
        lines.append(entries + ".")
        if report.clipsAdded + report.clipsUnchanged + report.emptyWindows > 0 {
            var audio = "Audio files: \(report.clipsAdded) new, \(report.clipsUnchanged) unchanged"
            if report.emptyWindows > 0 { audio += "; \(plural(report.emptyWindows, "time window")) had no audio" }
            lines.append(audio + ".")
        }
        return lines
    }

    static func problemLines(_ problems: [HistoryProblem]) -> [String] {
        let informational = HistoryImportReport.informational
        let ordered = problems.filter { !informational.contains($0.kind) } + problems.filter { informational.contains($0.kind) }
        let lines = ordered.map { problem in
            let place = problem.day ?? "Export"
            let times = problem.count > 1 ? " (\(problem.count))" : ""
            return "\(place): \(sentence(problem.kind))\(times)"
        }
        guard lines.count > problemLines else { return lines }
        return Array(lines.prefix(problemLines)) + ["And \(lines.count - problemLines) more."]
    }

    /// One problem kind in plain words. None names a file's content.
    public static func sentence(_ kind: HistoryProblem.Kind) -> String {
        switch kind {
        case .notAFolder: "Something Keeper expected to be a folder isn't one."
        case .notAnExport: "This isn't a Limitless export folder."
        case .unreadableFolder: "A folder couldn't be read."
        case .linkNotFollowed: "A link was skipped. Keeper never follows links in an export."
        case .tooManyDays: "The export has more days than Keeper reads at once."
        case .ignoredName: "Files Keeper doesn't use were skipped."
        case .manifestUnreadable: "The day's _complete.json couldn't be read, so its text wasn't used."
        case .manifestDisagrees: "The day's pages don't match its _complete.json, so its text wasn't used."
        case .pageMissing: "A page of the day is missing, so its text wasn't used. If the folder is in a cloud service, download it first."
        case .pageUnexpected: "The day has pages its _complete.json doesn't list, so its text wasn't used."
        case .pageUnreadable: "A page couldn't be read, so the day's text wasn't used."
        case .pageTooLarge: "A page is larger than Keeper reads, so the day's text wasn't used."
        case .pageHashMismatch: "A page changed after it was exported, so the day's text wasn't used."
        case .pageChainBroken: "The day's pages don't follow on from each other, so its text wasn't used."
        case .countMismatch: "The day's number of entries doesn't match its _complete.json, so its text wasn't used."
        case .dayTooLarge: "The day is larger than Keeper reads at once, so its text wasn't used."
        case .tooManyPages: "The day has more pages than Keeper reads at once, so its text wasn't used."
        case .dayIncomplete: "This day is still being exported. Import again when the export finishes."
        case .dayTruncated: "The export stopped partway through this day."
        case .dayAlreadyComplete: "Already imported from a finished day, so this unfinished copy was skipped."
        case .lifelogUnusable: "Entries without an ID or with times Keeper can't use were skipped."
        case .lifelogTruncated: "Some entries exceed the length Keeper can keep."
        case .windowsUnreadable: "The day's audio list couldn't be read, so its audio wasn't kept."
        case .windowLineUnreadable: "A line of the day's audio list couldn't be read."
        case .windowRecordInvalid: "An audio record Keeper can't use was skipped."
        case .audioMissing: "An audio file the export lists is missing."
        case .audioSizeMismatch: "An audio file's size doesn't match the export's record, so it wasn't kept."
        case .audioHashMismatch: "An audio file changed after it was exported, so it wasn't kept."
        case .audioNotOgg: "A file listed as audio isn't Ogg audio, so it wasn't kept."
        case .audioTooLarge: "An audio file is larger than Keeper keeps."
        case .audioUnrecorded: "Audio files the export doesn't list were skipped."
        case .audioConflict: "A different copy of audio Keeper already has was found. Keeper kept the first."
        case .audioNotSaved: "Audio couldn't be saved on this iPhone."
        case .dayNotSaved: "This day wasn't saved."
        }
    }

    static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}
#endif
