import Foundation
import PendantAudio
import PendantCore
import SwiftUI

/// A browsable recording library. Present inside the app's NavigationStack.
public struct RecordingsView: View {
    private struct LibraryID: Hashable {
        let archive: ObjectIdentifier
        let derivedRoot: URL
        let maximumGap: TimeInterval
    }
    private let libraryID: LibraryID?
    private let refreshID: Int
    private let onRefresh: (RecordingIndex.Snapshot) -> Void
    private let detail: (Recording, RecordingIndex) -> AnyView
    private let makeIndex: @Sendable () throws -> RecordingIndex

    /// Uses the app's open archive. Put regenerable files in a separate app-owned directory.
    public init(archive: Archive, derivedRoot: URL, maximumGap: TimeInterval = 30) {
        refreshID = 0
        onRefresh = { _ in }
        detail = { AnyView(RecordingDetailView(recording: $0, index: $1)) }
        libraryID = LibraryID(archive: ObjectIdentifier(archive), derivedRoot: derivedRoot, maximumGap: maximumGap)
        makeIndex = RecordingIndex.loader(archive: archive, derivedRoot: derivedRoot, maximumGap: maximumGap)
    }

    /// Shares the host's index and reloads when the host reports an archive change.
    public init<Detail: View>(
        index: RecordingIndex, refreshID: Int, onRefresh: @escaping (RecordingIndex.Snapshot) -> Void,
        @ViewBuilder detail: @escaping (Recording, RecordingIndex) -> Detail
    ) {
        libraryID = nil
        makeIndex = { index }
        self.refreshID = refreshID
        self.onRefresh = onRefresh
        self.detail = { AnyView(detail($0, $1)) }
    }

    public var body: some View {
        RecordingLibrary(makeIndex: makeIndex, refreshID: refreshID, onRefresh: onRefresh, detail: detail)
            .id(libraryID)
    }
}

private struct RecordingLibrary: View {
    let makeIndex: @Sendable () throws -> RecordingIndex
    let refreshID: Int
    let onRefresh: (RecordingIndex.Snapshot) -> Void
    let detail: (Recording, RecordingIndex) -> AnyView
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var library: (index: RecordingIndex, snapshot: RecordingIndex.Snapshot)?
    @State private var loadedRefreshID: Int?
    @State private var refreshAttempt: UUID?
    @State private var indexingProgress: RecordingIndex.IndexProgress?
    @State private var failure: String?

    init(makeIndex: @escaping @Sendable () throws -> RecordingIndex, refreshID: Int,
         onRefresh: @escaping (RecordingIndex.Snapshot) -> Void,
         detail: @escaping (Recording, RecordingIndex) -> AnyView) {
        self.makeIndex = makeIndex
        self.refreshID = refreshID
        self.onRefresh = onRefresh
        self.detail = detail
    }

    var body: some View {
        let loading = refreshAttempt != nil
        List {
            if loading, let indexingProgress {
                VStack(alignment: .leading) {
                    switch indexingProgress {
                    case .readingLedger(let entries):
                        ProgressView("Reading the recording ledger…")
                        if entries > 0 {
                            Text("\(entries.formatted()) ledger entries read")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    case .checkingPages(let checked, let total):
                        if total > 0 {
                            ProgressView(value: Double(checked), total: Double(total)) {
                                Text("Indexing recordings…")
                            } currentValueLabel: {
                                Text("\(checked.formatted()) of \(total.formatted()) pages")
                            }
                        } else {
                            ProgressView("Indexing recordings…")
                        }
                    }
                }
            }
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                    Button("Retry") { Task { await refresh() } }
                }
            }
            if let (index, snapshot) = library {
                let grouped = recordingsByDay(snapshot.recordings)
                if !snapshot.issues.isEmpty {
                    Section {
                        NavigationLink {
                            List(snapshot.issues) { IssueRow(issue: $0) }
                                .navigationTitle("Archive Issues")
                        } label: {
                            Label("Archive Issues (\(snapshot.issues.count))", systemImage: "exclamationmark.triangle")
                        }
                    }
                }
                if grouped.isEmpty && !loading && failure == nil {
                    ContentUnavailableView("No Recordings", systemImage: "waveform")
                }
                ForEach(grouped.keys.sorted(by: >), id: \.self) { day in
                    Section {
                        ForEach(grouped[day] ?? []) { recording in
                            NavigationLink {
                                detail(recording, index)
                            } label: {
                                LabeledContent {
                                    if recording.inICloudDrive {
                                        Image(systemName: "icloud").accessibilityLabel("In iCloud Drive")
                                    }
                                    Text(clockTime(recording.duration)).monospacedDigit()
                                } label: {
                                    Text(recording.start, format: .dateTime.hour().minute().second())
                                }
                            }
                        }
                    } header: {
                        Text(day, format: .dateTime.weekday(.wide).month(.wide).day().year())
                    }
                }
            }
        }
        .navigationTitle("Recordings")
        .task(id: refreshID) { if loadedRefreshID != refreshID { await refresh() } }
        .refreshable { await refresh() }
    }

    private func recordingsByDay(_ recordings: [Recording]) -> [Date: [Recording]] {
        var calendar = calendar
        calendar.timeZone = timeZone
        return Dictionary(grouping: recordings, by: { calendar.startOfDay(for: $0.start) })
    }

    @MainActor
    private func refresh() async {
        let attempt = UUID()
        refreshAttempt = attempt
        indexingProgress = .readingLedger(entries: 0)
        failure = nil
        let (updates, reporter) = AsyncStream<RecordingIndex.IndexProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let updateProgress = Task {
            for await update in updates {
                guard refreshAttempt == attempt else { return }
                indexingProgress = update
            }
        }
        defer {
            reporter.finish()
            updateProgress.cancel()
            if refreshAttempt == attempt {
                refreshAttempt = nil
                indexingProgress = nil
            }
        }
        do {
            let makeIndex = self.makeIndex
            let updated = try await performAudioWork {
                let index = try makeIndex()
                let snapshot = try index.refresh(reporting: { update in reporter.yield(update) })
                return (index, snapshot)
            }
            guard refreshAttempt == attempt else { return }
            library = updated
            loadedRefreshID = refreshID
            onRefresh(updated.1)
        } catch is CancellationError {
            return
        } catch {
            if refreshAttempt == attempt { failure = error.localizedDescription }
        }
    }
}

struct IssueRow: View {
    let issue: RecordingIssue

    var body: some View {
        VStack(alignment: .leading) {
            Text(reason)
            Text("\(issue.scope.device) · Session \(issue.scope.session) · Epoch \(issue.scope.epoch)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var reason: String {
        let index = issue.indices.lowerBound
        switch issue.reason {
        case .missingPages:
            if issue.indices.lowerBound == issue.indices.upperBound { return "Missing page \(index)" }
            return "Missing pages \(index)–\(issue.indices.upperBound)"
        case .unreadablePage: return "Unreadable page \(index)"
        case .hashMismatch: return "Page \(index) failed its integrity check"
        case .malformedPage: return "Malformed page \(index)"
        case .identityMismatch: return "Page \(index) does not match its ledger entry"
        case .encryptedPage: return "Page \(index) may be encrypted"
        case .unsupportedPackets: return "Page \(index) contains unsupported Opus packets"
        }
    }
}

func clockTime(_ seconds: TimeInterval) -> String {
    let duration = Duration.seconds(seconds.rounded())
    let pattern: Duration.TimeFormatStyle.Pattern = seconds.rounded() >= 3_600 ? .hourMinuteSecond : .minuteSecond
    return duration.formatted(.time(pattern: pattern))
}

func performAudioWork<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated, operation: work)
    return try await withTaskCancellationHandler {
        let result = try await task.value
        try Task.checkCancellation()
        return result
    } onCancel: {
        task.cancel()
    }
}
