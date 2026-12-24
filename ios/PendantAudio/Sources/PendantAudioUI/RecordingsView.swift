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
                let recordings = snapshot.listedRecordings
                let visible = threshold > 0
                    ? recordings.filter { $0.duration >= threshold }
                    : recordings
                let hiddenCount = recordings.count - visible.count
                let grouped = recordingsByDay(visible)
                RecordingCoverageRows(days: snapshot.audioByDay)
                if !snapshot.issues.isEmpty {
                    Section {
                        NavigationLink {
                            List {
                                Text("A page is a small block of data from your Pendant. One recording can span many pages. The pages below aren’t included in playback or transcripts.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                ArchiveIssueRows(issues: snapshot.issues)
                            }
                            .navigationTitle("Archive Issues")
                        } label: {
                            Label("Archive Issues", systemImage: "exclamationmark.triangle")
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
                                    if let start = recording.calendarStart {
                                        Text(start, format: .dateTime.hour().minute().second())
                                    } else {
                                        Label("Private · Page \(recording.firstIndex)", systemImage: "lock")
                                    }
                                }
                            }
                        }
                    } header: {
                        if day == .distantPast { Text(Recording.unknownDateLabel) }
                        else { Text(day, format: .dateTime.weekday(.wide).month(.wide).day().year()) }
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
        return Dictionary(grouping: recordings) { recording in
            recording.calendarStart.map { calendar.startOfDay(for: $0) } ?? .distantPast
        }
    }

    @MainActor
    private func refresh(force: Bool = false) async {
        await load.refresh(id: refreshID, force: force, makeIndex: makeIndex, onRefresh: onRefresh)
    }
}

/// A list filter must never make an indexed recording look like a failed sync.
private struct RecordingCoverageRows: View {
    let days: [String: RecordingDayCoverage]

    var body: some View {
        let recent = days.keys.filter { $0 != Recording.unknownDateLabel }.sorted(by: >).prefix(2)
        if let newest = recent.first, days[newest]?.missingAudioExplanation != nil {
            Section("Latest archive days") {
                ForEach(Array(recent), id: \.self) { day in
                    if let detail = days[day], let explanation = detail.missingAudioExplanation {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(day) · \(detail.total.formatted()) pages").font(.subheadline.bold())
                            Text(explanation).font(.subheadline)
                        }
                    }
                }
            }
        }
    }
}

struct ArchiveIssueRows: View {
    let issues: [RecordingIssue]

    var body: some View {
        ForEach(RecordingIssue.groupedForDisplay(issues)) { IssueRow(issue: $0) }
    }
}

private struct IssueRow: View {
    let issue: RecordingIssue

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text("Session \(String(issue.scope.session)) · Epoch \(issue.scope.epoch)")
                Text("Pendant \(issue.scope.device)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                if let explanation {
                    Text(explanation).font(.subheadline)
                }
                Text(pageRange).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var pageRange: String {
        let first = issue.indices.lowerBound
        let last = issue.indices.upperBound
        if first == last { return "Page \(first)" }
        let count = UInt64(last) - UInt64(first) + 1
        return "\(count.formatted()) pages · \(first)–\(last)"
    }

    private var title: String {
        switch issue.reason {
        case .missingPages: "Missing data"
        case .unreadablePage: "Can’t read saved data"
        case .hashMismatch: "Integrity check failed"
        case .malformedPage: "Invalid page format"
        case .identityMismatch: "Page doesn’t match the archive entry"
        case .encryptedPage: "Audio marked as encrypted"
        case .unrecognizedData: "No audio recognized"
        case .unavailableAudio: "Page details unavailable"
        case .unsupportedPackets: "Unsupported Opus audio"
        }
    }

    private var explanation: String? {
        switch issue.reason {
        case .encryptedPage:
            "Keeper found an encrypted audio field. It can’t play or transcribe this part."
        case .unrecognizedData:
            "Keeper found no playable audio or encryption marker. This could be device data."
        case .unavailableAudio:
            "The archive lists this data in iCloud Drive. The saved details don’t say why Keeper skipped it."
        default: nil
        }
    }
}

func clockTime(_ seconds: TimeInterval) -> String {
    let duration = Duration.seconds(seconds.rounded())
    let pattern: Duration.TimeFormatStyle.Pattern = seconds.rounded() >= 3_600 ? .hourMinuteSecond : .minuteSecond
    return duration.formatted(.time(pattern: pattern))
}
