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
    private let beginRefresh: @MainActor () -> @MainActor (RecordingIndex.Snapshot?) -> Bool
    private let detail: (Recording, RecordingIndex) -> AnyView
    private let makeIndex: @Sendable () throws -> RecordingIndex

    /// Uses the app's open archive. Put regenerable files in a separate app-owned directory.
    public init(archive: Archive, derivedRoot: URL, maximumGap: TimeInterval = 30) {
        refreshID = 0
        beginRefresh = { { snapshot in snapshot != nil } }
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
        beginRefresh = { { snapshot in
            guard let snapshot else { return false }
            onRefresh(snapshot)
            return true
        } }
        self.detail = { AnyView(detail($0, $1)) }
    }

    /// Like `init(index:refreshID:onRefresh:detail:)`, with a call before each scan starts. It returns
    /// what to do when that scan ends: with its snapshot, or with nil when it failed or was cancelled.
    /// That call says whether the host accepts the scan; the list shows a scan's recordings only once
    /// it is accepted, and otherwise keeps what it showed. A scan replaced by a newer one before it
    /// ends calls nothing.
    public init<Detail: View>(
        index: RecordingIndex, refreshID: Int,
        beginRefresh: @escaping @MainActor () -> @MainActor (RecordingIndex.Snapshot?) -> Bool,
        @ViewBuilder detail: @escaping (Recording, RecordingIndex) -> Detail
    ) {
        libraryID = nil
        makeIndex = { index }
        self.refreshID = refreshID
        self.beginRefresh = beginRefresh
        self.detail = { AnyView(detail($0, $1)) }
    }

    public var body: some View {
        RecordingLibrary(makeIndex: makeIndex, refreshID: refreshID, beginRefresh: beginRefresh, detail: detail)
            .id(libraryID)
    }
}

private struct RecordingLibrary: View {
    let makeIndex: @Sendable () throws -> RecordingIndex
    let refreshID: Int
    let beginRefresh: @MainActor () -> @MainActor (RecordingIndex.Snapshot?) -> Bool
    let detail: (Recording, RecordingIndex) -> AnyView
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var library: (index: RecordingIndex, snapshot: RecordingIndex.Snapshot)?
    @State private var loadedRefreshID: Int?
    @State private var refreshAttempt: UUID?
    @State private var failure: String?

    init(makeIndex: @escaping @Sendable () throws -> RecordingIndex, refreshID: Int,
         beginRefresh: @escaping @MainActor () -> @MainActor (RecordingIndex.Snapshot?) -> Bool,
         detail: @escaping (Recording, RecordingIndex) -> AnyView) {
        self.makeIndex = makeIndex
        self.refreshID = refreshID
        self.beginRefresh = beginRefresh
        self.detail = detail
    }

    var body: some View {
        let loading = refreshAttempt != nil
        List {
            if loading {
                ProgressView("Indexing recordings…")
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
        failure = nil
        defer { if refreshAttempt == attempt { refreshAttempt = nil } }
        let finish = beginRefresh()
        do {
            let makeIndex = self.makeIndex
            let updated = try await performAudioWork {
                let index = try makeIndex()
                return (index, try index.refresh())
            }
            guard refreshAttempt == attempt else { return }
            // Shown only once the host accepts it: a scan made while the iPhone locked can miss pages.
            if finish(updated.1) {
                library = updated
                loadedRefreshID = refreshID
            } else {
                failure = "Keeper couldn't read every recording just now. Unlock your iPhone and pull to refresh."
            }
        } catch is CancellationError {
            _ = finish(nil)
        } catch {
            _ = finish(nil)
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
