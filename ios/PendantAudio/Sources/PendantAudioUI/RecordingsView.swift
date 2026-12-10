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
    private let sharedLoad: RecordingLibraryLoad?
    private let refreshID: Int
    private let onRefresh: @MainActor @Sendable (RecordingIndex.Snapshot) -> Void
    private let detail: (Recording, RecordingIndex) -> AnyView
    private let makeIndex: @Sendable () throws -> RecordingIndex

    /// Uses the app's open archive. Put regenerable files in a separate app-owned directory.
    public init(archive: Archive, derivedRoot: URL, maximumGap: TimeInterval = 30) {
        sharedLoad = nil
        refreshID = 0
        onRefresh = { _ in }
        detail = { AnyView(RecordingDetailView(recording: $0, index: $1)) }
        libraryID = LibraryID(archive: ObjectIdentifier(archive), derivedRoot: derivedRoot, maximumGap: maximumGap)
        makeIndex = RecordingIndex.loader(archive: archive, derivedRoot: derivedRoot, maximumGap: maximumGap)
    }

    /// Shares the host's index and reloads when the host reports an archive change.
    public init<Detail: View>(
        index: RecordingIndex, refreshID: Int, load: RecordingLibraryLoad? = nil,
        onRefresh: @escaping @MainActor @Sendable (RecordingIndex.Snapshot) -> Void,
        @ViewBuilder detail: @escaping (Recording, RecordingIndex) -> Detail
    ) {
        libraryID = nil
        sharedLoad = load
        makeIndex = { index }
        self.refreshID = refreshID
        self.onRefresh = onRefresh
        self.detail = { AnyView(detail($0, $1)) }
    }

    public var body: some View {
        RecordingLibrary(makeIndex: makeIndex, refreshID: refreshID, sharedLoad: sharedLoad,
                         onRefresh: onRefresh, detail: detail)
            .id(libraryID)
    }
}

private struct RecordingLibrary: View {
    let makeIndex: @Sendable () throws -> RecordingIndex
    let refreshID: Int
    let sharedLoad: RecordingLibraryLoad?
    let onRefresh: @MainActor @Sendable (RecordingIndex.Snapshot) -> Void
    let detail: (Recording, RecordingIndex) -> AnyView
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @AppStorage("keeper.recordings.minDurationSeconds") private var minDurationSeconds = 3
    @State private var localLoad = RecordingLibraryLoad()
    private var load: RecordingLibraryLoad { sharedLoad ?? localLoad }

    init(makeIndex: @escaping @Sendable () throws -> RecordingIndex, refreshID: Int, sharedLoad: RecordingLibraryLoad?,
         onRefresh: @escaping @MainActor @Sendable (RecordingIndex.Snapshot) -> Void,
         detail: @escaping (Recording, RecordingIndex) -> AnyView) {
        self.makeIndex = makeIndex
        self.refreshID = refreshID
        self.sharedLoad = sharedLoad
        self.onRefresh = onRefresh
        self.detail = detail
    }

    var body: some View {
        let loading = load.isLoading
        List {
            if let indexingProgress = load.progress {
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
            if let failure = load.failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                    Button("Retry") { Task { await refresh(force: true) } }
                }
            }
            if let (index, snapshot) = load.library {
                let threshold = Double(max(0, minDurationSeconds))
                let visible = threshold > 0
                    ? snapshot.recordings.filter { $0.duration >= threshold }
                    : snapshot.recordings
                let hiddenCount = snapshot.recordings.count - visible.count
                let grouped = recordingsByDay(visible)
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
                if hiddenCount > 0 {
                    Section {
                        HStack {
                            Text("Hiding \(hiddenCount.formatted()) clips under \(minDurationSeconds)s")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Show all") { minDurationSeconds = 0 }
                                .font(.footnote)
                        }
                    }
                }
                if grouped.isEmpty && !loading && load.failure == nil {
                    ContentUnavailableView(
                        hiddenCount > 0 ? "No Recordings Over \(minDurationSeconds)s" : "No Recordings",
                        systemImage: "waveform"
                    )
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
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("Minimum length", selection: $minDurationSeconds) {
                        Text("All recordings").tag(0)
                        Text("3+ seconds").tag(3)
                        Text("5+ seconds").tag(5)
                        Text("15+ seconds").tag(15)
                    }
                } label: {
                    Label("Filter", systemImage: minDurationSeconds > 0
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: refreshID) { await refresh() }
        .refreshable { await refresh(force: true) }
    }

    private func recordingsByDay(_ recordings: [Recording]) -> [Date: [Recording]] {
        var calendar = calendar
        calendar.timeZone = timeZone
        return Dictionary(grouping: recordings, by: { calendar.startOfDay(for: $0.start) })
    }

    @MainActor
    private func refresh(force: Bool = false) async {
        await load.refresh(id: refreshID, force: force, makeIndex: makeIndex, onRefresh: onRefresh)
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
