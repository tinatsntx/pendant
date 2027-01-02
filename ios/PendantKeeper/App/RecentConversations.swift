import Foundation
import PendantAssistant
import PendantAudio
import PendantConversations
import PendantCore
import PendantModels
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI
import UIKit

extension RecentConversation {
    var possiblePlayback: Bool {
        notes?.title.hasPrefix("Likely playback · ") == true ||
        PlaybackTimes.saved.overlaps(from: start, through: end) ||
        passages.contains { MeetingSignal.likelyPlayback($0.text) }
    }

    /// Suggestions skip a possible broadcast. Folding the *whole* conversation
    /// needs stronger evidence so a nearby personal reply stays visible.
    func foldAsPlayback(during times: PlaybackTimes) -> Bool {
        if times.ownerMarked(from: start, through: end) { return true }
        let signals = passages.map { times.detectedPlayback(at: $0.start) || MeetingSignal.likelyPlayback($0.text) }
        let model = notes?.title.hasPrefix("Likely playback · ") == true
        guard model || signals.contains(true) else { return false }
        // Recognition can join a TV host and an answer from the room into
        // one segment. A personal reply still counts inside a marked segment.
        let reply = passages.contains { MeetingSignal.isPersonalReply($0.text) }
        return MeetingSignal.foldPlayback(signals, modelSuggestsPlayback: model, includesPersonalReply: reply)
    }
}

struct MeetingRoute: Hashable {
    let day: String
    let anchor: PassageAnchor
}

struct ConversationDayRoute: Hashable {
    let day: String
}

enum Meetings {
    static func reader(_ store: TranscriptStore) async throws -> ConversationCardReader {
        guard let privacy = KeeperPrivacy.shared else { throw HandoffRefusal.stale }
        if await privacy.marks.unavailable() != nil { await KeeperAutomation.todayPrivacyRefresh.run() }
        try Task.checkCancellation()
        guard await privacy.marks.unavailable() == nil else { throw HandoffRefusal.stale }
        let support = try SyncJournalStore.defaultDirectory()
        return ConversationCardReader(store: store, cache: ConversationCache(support: support), marks: privacy.marks)
    }

    /// Resolve just the newest saved clips for the on-screen preview. This index
    /// is private to a single read. It is never installed in KeeperPrivacy or
    /// passed to summaries, actions, Shortcuts, or sharing.
    @MainActor static func preview(store: TranscriptStore, day: String, index: RecordingIndex?) async throws -> [RecentConversation] {
        guard let privacy = KeeperPrivacy.shared else { return [] }
        return try await preview(store: store, day: day, index: index, privacy: privacy.marks,
                                 support: SyncJournalStore.defaultDirectory())
    }

    @MainActor static func preview(store: TranscriptStore, day: String, index: RecordingIndex?,
                                   privacy: StoredPrivacyMarks, support: URL) async throws -> [RecentConversation] {
        guard privacy.archive.current == nil else { return [] }
        return try await checkedPreview(store: store, day: day, index: index, privacy: privacy,
                                        support: support, anchor: nil) { reader, snapshot in
            try await reader.preview(snapshot)
        } ?? []
    }

    @MainActor static func opening(store: TranscriptStore, route: MeetingRoute,
                                   index: RecordingIndex?) async throws -> ConversationExcerpt? {
        guard let privacy = KeeperPrivacy.shared else { return nil }
        return try await opening(store: store, route: route, index: index, privacy: privacy.marks,
                                 support: SyncJournalStore.defaultDirectory())
    }

    @MainActor static func opening(store: TranscriptStore, route: MeetingRoute, index: RecordingIndex?,
                                   privacy: StoredPrivacyMarks, support: URL) async throws -> ConversationExcerpt? {
        try await checkedPreview(store: store, day: route.day, index: index, privacy: privacy,
                                 support: support, anchor: route.anchor) { reader, snapshot in
            try await reader.opening(snapshot, containing: route.anchor)
        }
    }

    @MainActor private static func checkedPreview<Content: Sendable>(
        store: TranscriptStore, day: String, index: RecordingIndex?, privacy: StoredPrivacyMarks,
        support: URL, anchor: PassageAnchor?,
        read: @MainActor (ConversationCardReader, TranscriptDaySnapshot) async throws -> Content?
    ) async throws -> Content? {
        guard KeeperMedia.isUnlocked else { return nil }
        let changes = KeeperMedia.protectedDataChanges
        let revision = privacy.handoffRevision()
        let epoch = privacy.epoch.value
        let partial = ArchivePageIndex(archiveGeneration: privacy.archiveGeneration, requiresTrustedDates: true)
        let scan = partial.beginScan()
        let snapshot: TranscriptDaySnapshot
        if let anchor {
            snapshot = try await store.openingSnapshot(on: day, recordingID: anchor.recordingID)
        } else {
            snapshot = try await store.latestSnapshot(on: day, limit: 3)
        }
        guard !snapshot.transcripts.isEmpty else { return nil }
        let cache = ConversationCache(support: support)
        if privacy.archive.current != nil {
            // The real clock already covers this clip. Don't open thousands of
            // audio pages again or queue behind a scan for unrelated recordings.
            // A single clip still lacks the surrounding conversation. With any
            // Private marks, wait for the entire day to be grouped and checked.
            guard await unmarked(privacy) else { return nil }
            let result = try await read(ConversationCardReader(store: store, cache: cache, marks: privacy), snapshot)
            guard await unmarked(privacy), !Task.isCancelled, KeeperMedia.isUnlocked, KeeperMedia.protectedDataChanges == changes,
                  privacy.archive.current != nil, privacy.epoch.value == epoch,
                  privacy.handoffRevision() == revision else { return nil }
            return result
        }
        let work = Task.detached(priority: .userInitiated) { () throws -> ArchivePageClock in
            guard privacy.allowsUnmarkedPreview() else { throw HandoffRefusal.stale }
            var pages: [ArchivePageClock.Page] = []
            for (id, read) in snapshot.transcripts {
                try Task.checkCancellation()
                let t = read.transcript
                guard let source = TranscriptSource.checked(recordingID: id, audio: nil,
                    revision: t.sourceRevision?.revision, span: t.coveredSpan, version: read.version,
                    untrusted: t.recordingID != id), source.endKnown, !source.untrusted else { throw HandoffRefusal.stale }
                let range = source.range
                let scope = try PageScope(device: range.device, session: range.session, epoch: range.epoch)
                let spans: [RecordingPageSpan]
                if let index {
                    spans = try index.previewSpans(scope: scope, pages: range.firstPage...range.lastPage)
                } else {
                    let root = support.resolvingSymlinksInPath().appending(path: "Archive")
                    spans = try RecordingIndex.previewSpans(in: root, scope: scope, pages: range.firstPage...range.lastPage)
                }
                pages += spans.map { ArchivePageClock.Page(device: range.device, session: range.session,
                                                            epoch: range.epoch, page: $0.page, span: $0.span) }
            }
            return ArchivePageClock(pages: pages)
        }
        let clock = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        guard partial.finish(scan, clock: clock, unlockedThroughout:
            KeeperMedia.isUnlocked && KeeperMedia.protectedDataChanges == changes) == .accepted else { return nil }
        let marks = StoredPrivacyMarks(library: privacy.library, transcripts: privacy.transcripts,
                                       archive: partial, pending: privacy.pending)
        let rows = try await read(ConversationCardReader(store: store, cache: cache, marks: marks), snapshot)
        guard await unmarked(privacy), !Task.isCancelled, KeeperMedia.isUnlocked, KeeperMedia.protectedDataChanges == changes,
              partial.current != nil,
              privacy.handoffRevision() == revision, privacy.epoch.value == epoch else { return nil }
        return rows
    }

    // Reading the marks file is synchronous. Keep it off the UI executor.
    private static func unmarked(_ privacy: StoredPrivacyMarks) async -> Bool {
        !Task.isCancelled && privacy.allowsUnmarkedPreview()
    }

    static func writer() async -> ConversationWriter {
        let apple = (try? KeeperPrivacy.shared?.library.loadCatalog())?.provider("apple").map { AppleOnDeviceProvider(spec: $0) }
        return ConversationWriter(provider: apple)
    }

    static func days(_ zone: TimeZone) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = zone
        format.dateFormat = "yyyy-MM-dd"
        let now = Date()
        return [now, calendar.date(byAdding: .day, value: -1, to: now)].compactMap { $0.map { format.string(from: $0) } }
    }
}

struct TimelineDay: Identifiable, Sendable {
    let id: String
    let title: String
    let conversations: [RecentConversation]
    let playback: [RecentConversation]

    static func group(_ items: [RecentConversation], on day: String, zone: TimeZone) async -> Self {
        let times = PlaybackTimes.saved
        var normal: [RecentConversation] = []
        var playback: [RecentConversation] = []
        for item in items {
            if item.notes != nil && item.foldAsPlayback(during: times) { playback.append(item) }
            else { normal.append(item) }
        }
        let names = Meetings.days(zone)
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMdy")
        let date = items.first.map { formatter.string(from: $0.start) } ?? day
        let title = day == names.first ? "Today" : day == names.last ? "Yesterday" : date
        return Self(id: day, title: title, conversations: normal, playback: playback)
    }
}

private struct MeetingRead: Equatable {
    let active: Bool
    let revision: Int
    let refresh: Int
    let ready: Int
}

struct RecentConversations: View {
    let store: TranscriptStore
    let refresh: Int
    var earlierDay: String? = nil
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @Environment(\.scenePhase) private var phase
    @Environment(KeeperNavigation.self) private var navigation
    @State private var groups: [TimelineDay] = []
    @State private var dates: [TranscriptCalendarDay] = []
    @State private var hasDates = false
    @State private var written: RecentConversation?
    @State private var loaded: MeetingRead?
    @State private var preview: MeetingRead?
    @State private var unavailable = false
    @State private var retry = 0
    @State private var dayChange = 0
    @State private var queued = 0
    @State private var recentQueued: Int?
    @State private var lastTranscribedAt: Date?
    @State private var lastTranscribedRecordingStart: Date?
    @State private var speechIssue: String?
    @State private var setup = false
    #if KEEPER_AI_NETWORK
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    #endif
    @State private var drafted: Set<String> = []
    @AppStorage("keeper.transcription.minimumDurationSeconds") private var skipUnder: Double = 0

    private var read: MeetingRead {
        let state = KeeperAIState.shared
        return MeetingRead(active: phase == .active && state.privacyReadable && KeeperMedia.isUnlocked,
                           revision: state.privacyRevision, refresh: refresh &+ dayChange &+ retry &+ automation.notesRevision,
                           ready: automation.media?.privacyReadyRevision ?? -1)
    }

    private var idle: Bool {
        read.active && engine.linkReadsAllowed && !engine.exporting && !engine.diskFull && !engine.recoveryNeeded
    }

    var body: some View {
        let key = read
        let visible = key.active && (loaded?.revision == key.revision || preview?.revision == key.revision)
        let latest = groups.first?.conversations.first
        if earlierDay == nil, key.active {
            FullPendantWarning(latestDay: visible && !unavailable ? groups.first?.title : nil)
        }
        Section {
            if !key.active {
                Label("Unlock Keeper to see conversations.", systemImage: "lock")
            } else if unavailable {
                if let date = dates.first { dateLink(date) }
                Label("Keeper couldn’t check these conversations yet. It will try again when the recordings are ready.",
                      systemImage: "lock")
                Button("Check again") { retry &+= 1; automation.retryRecent() }
            } else if visible && !groups.isEmpty {
                ForEach(groups) { group in
                    TimelineDayRows(group: group, written: written, drafted: drafted)
                }
            } else if hasDates && !dates.isEmpty && loaded == nil {
                // Useful even before the page clock is ready. Day metadata
                // contains no transcript words or card titles.
                if let date = dates.first { dateLink(date) }
            } else if let earlierDay, loaded != nil {
                Text("No saved speech for \(earlierDay).").foregroundStyle(.secondary)
            } else if let start = automation.media?.latestRecordingStart {
                Button { navigation.tab = .recordings } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Listen to saved recordings", systemImage: "waveform")
                        Text("Latest · \(start.formatted(date: .abbreviated, time: .shortened))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else if hasDates && dates.isEmpty && loaded != nil {
                Text("No dated transcripts yet. You can listen to saved audio in Recordings.")
                    .foregroundStyle(.secondary)
                Button("Open Recordings") { navigation.tab = .recordings }
            } else {
                Button { navigation.tab = .recordings } label: {
                    Label("Browse saved recordings", systemImage: "waveform")
                }
            }
            if key.active, earlierDay == nil, dates.count > 1 {
                DisclosureGroup("All dates · \(dates.count)") {
                    ForEach(dates) { date in dateLink(date) }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in dayChange &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: .keeperPlaybackChanged)) { _ in retry &+= 1 }
        .task(id: key) { await followConversations(key) }
        .task(id: idle && !automation.recentRunning && loaded == key ? latest?.fingerprint : nil) {
            guard idle, !automation.recentRunning, loaded == key, let latest, latest.notes != nil, !latest.modelWritten else { return }
            let reader = try? await Meetings.reader(store)
            let result = try? await reader?.summarize(latest, with: Meetings.writer())
            if !Task.isCancelled && read == key { written = result }
        }
        #if KEEPER_AI_NETWORK
        .task(id: lastSave) {
            if #available(iOS 26.0, *) { drafted = MeetingShortcuts.draftIDs() }
        }
        #endif
        if earlierDay == nil, key.active {
            Section {
                if speechIssue != nil && !automation.recentRunning {
                    Button("Set up speech on this iPhone") { setup = true }
                }
                DisclosureGroup("Sync & transcription") { status }
            }
            .task(id: key.active) { await followStatus() }
            .sheet(isPresented: $setup) {
                NavigationStack {
                    List {
                        KeeperSpeechLanguageSection()
                        Section {
                            Button("Allow on-device speech recognition") {
                                let language = KeeperTranscriptionLanguage.shared.choice(for: nil).transcriptionLocale
                                Task {
                                    speechIssue = try? await OnDeviceTranscriber(language).prepareAutomaticSpeech()
                                    automation.retryRecent()
                                    setup = false
                                }
                            }
                        } footer: {
                            Text("For the standard speech recognizer, allow Speech Recognition once. If access was denied, turn it on in Settings → Privacy & Security → Speech Recognition.")
                        }
                    }
                    .navigationTitle("Automatic transcription")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { setup = false; automation.retryRecent() } }
                }
            }
        }
    }

    @ViewBuilder private func dateLink(_ date: TranscriptCalendarDay) -> some View {
        let label = Label("\(date.day) · \(date.recordings) \(date.recordings == 1 ? "clip" : "clips")",
                          systemImage: "calendar")
        if earlierDay == nil {
            NavigationLink(value: ConversationDayRoute(day: date.day)) { label }
        } else { label }
    }

    private func followStatus() async {
        for await _ in await store.updates() {
            guard !Task.isCancelled, read.active else { return }
            guard let state = try? await store.autoTranscriptionStatus() else { continue }
            guard !Task.isCancelled, read.active else { return }
            queued = state.queuedCount
            recentQueued = state.recentQueuedCount
            lastTranscribedAt = state.lastTranscribedAt
            lastTranscribedRecordingStart = state.lastTranscribedRecordingStart
            speechIssue = state.queuedCount > 0 ? state.engineUnavailableReason : nil
        }
    }

    private func followConversations(_ key: MeetingRead) async {
        // A refresh is not a reason to discard readable rows. A changed
        // privacy revision, lock or background transition always is.
        if !key.active || (loaded ?? preview)?.revision != key.revision {
            groups = []
            written = nil
            dates = []
            hasDates = false
            loaded = nil
            preview = nil
        }
        unavailable = false
        guard key.active else { return }
        for await _ in await store.updates(includeStatus: false, on: earlierDay) {
            do {
                let zone = await store.timeZone
                let saved = try await store.conversationDays()
                guard !Task.isCancelled, read == key else { return }
                let previousDay = dates.first?.day
                dates = saved.filter { earlierDay == nil || $0.day == earlierDay }
                hasDates = true
                let olderDays = dates.map(\.day)
                guard let day = olderDays.first else {
                    groups = []
                    loaded = key
                    unavailable = false
                    continue
                }
                let index = automation.media?.index
                // The first transcript for a new day should displace the old
                // date immediately after its own privacy checks. Don't wait
                // for the entire previous day to be read again.
                if previousDay != day {
                    loaded = nil
                    written = nil
                }
                if (previousDay != day || groups.isEmpty || index == nil),
                   let first = try? await Meetings.preview(store: store, day: day, index: index),
                   !first.isEmpty {
                    let group = await TimelineDay.group(first, on: day, zone: zone)
                    guard !Task.isCancelled, read == key else { return }
                    groups = [group]
                    preview = key
                    unavailable = false
                } else if index == nil {
                    guard !Task.isCancelled, read == key else { return }
                    groups = []
                    preview = nil
                }
                // A successful cold excerpt stays read-only until the live
                // archive opens. Its publication changes the observation key.
                guard index != nil else { continue }
                let reader = try await Meetings.reader(store)
                guard !Task.isCancelled, read == key else { return }
                var result: [TimelineDay] = []
                for day in olderDays {
                    guard !Task.isCancelled, read == key else { return }
                    let conversations = try await reader.recent(on: day)
                    guard !conversations.isEmpty else { continue }
                    let group = await TimelineDay.group(conversations, on: day, zone: zone)
                    guard !Task.isCancelled, read == key else { return }
                    result.append(group)
                    if loaded == nil {
                        groups = result
                        preview = key
                    }
                    if result.count == 2 { break }
                }
                guard !Task.isCancelled, read == key else { return }
                groups = result
                loaded = key
                preview = nil
                unavailable = false
            } catch {
                guard !Task.isCancelled, read == key else { return }
                // Never keep stale words after a failed privacy/version check.
                groups = []
                written = nil
                loaded = nil
                preview = nil
                // A page arriving during a scan can invalidate the full
                // index. Recheck these clips from scratch. No previous text,
                // cards or actions are reused when the full check fails.
                if let day = dates.first?.day, let index = automation.media?.index,
                   let fresh = try? await Meetings.preview(store: store, day: day, index: index),
                   !fresh.isEmpty {
                    let group = await TimelineDay.group(fresh, on: day, zone: await store.timeZone)
                    guard !Task.isCancelled, read == key else { return }
                    groups = [group]
                    preview = key
                    unavailable = false
                } else if !Task.isCancelled, read == key {
                    unavailable = true
                }
            }
        }
    }

    private var missingAudio: [String] {
        guard read.active, loaded == read, !unavailable, let media = automation.media else { return [] }
        // Match the archive's local folder day, not a rolling 48-hour
        // transcription cutoff. Don't diagnose a partial or stale scan.
        return Meetings.days(.current).enumerated().compactMap { offset, day in
            guard offset == 0 || groups.isEmpty, let stats = media.audioByDay[day],
                  engine.summary.days.first(where: { $0.day == day })?.pages == stats.total,
                  let reason = stats.missingAudioExplanation else { return nil }
            return (offset == 0 ? "Today" : "Yesterday") + " · \(stats.total.formatted()) pages. " + reason
        }
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 7) {
            PendantUpdateStatus()
            let warnings = missingAudio
            if !warnings.isEmpty {
                Label("No playable audio found for these dates", systemImage: "waveform.slash")
                    .font(.headline)
                ForEach(warnings, id: \.self) { explanation in
                    Text(explanation).font(.subheadline)
                }
                if let reading = engine.recordingAtCheck {
                    Text("Your Pendant reported “\(reading.label)” on \(reading.observed.formatted(date: .abbreviated, time: .shortened)). This shows its mode at that moment.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let latest = automation.media?.latestRecordingStart {
                    Text("Latest recording starts \(latest.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if read.active, loaded == read, !unavailable, let lastTranscribedAt {
                Label("Last automatic save \(lastTranscribedAt.formatted(date: .abbreviated, time: .shortened))",
                      systemImage: "text.bubble")
                    .font(.subheadline)
                if let date = lastTranscribedRecordingStart, automation.media?.includesCalendarStart(date) == true {
                    Text("Recorded \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if automation.media?.hasIndexed == true {
                    Text(lastTranscribedRecordingStart == nil ? "The recording may be older." : Recording.unknownDateLabel).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let saved = automation.lastBackgroundSave {
                Label("Saved in background \(saved.formatted(date: .abbreviated, time: .shortened))",
                      systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            if let issue = speechIssue, !automation.recentRunning {
                Label(issue, systemImage: "waveform.slash")
            } else if let checked = automation.media?.speechPagesChecked, automation.recentRunning,
                      automation.recentStatus == KeeperAutomation.checkingRecordings {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(checked > 0 ? "Indexing for transcription · \(checked.formatted()) pages checked" : "Reading the recording index…")
                        .monospacedDigit()
                }
            } else if let status = automation.recentStatus {
                HStack {
                    if automation.recentRunning { ProgressView().controlSize(.small) }
                    Text(status)
                }
            } else if let problem = automation.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
            } else if warnings.isEmpty && groups.isEmpty && queued == 0 && loaded == read {
                Button("Check speech setup") { setup = true }
            }
            if queued > 0 {
                if let recentQueued {
                    Text("Waiting for transcription · \(recentQueued) from the last 48 hours, \(max(0, queued - recentQueued)) older")
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(queued) clips waiting for transcription").foregroundStyle(.secondary)
                }
                if #available(iOS 26.0, *), speechIssue == nil {
                    let access = automation.speechAccess(engine)
                    if automation.catchUp.running {
                        Label(access == .betweenClips ? "Waiting for a sync or storage check to finish…" :
                            "Background run · \(automation.catchUp.savedCount) saved", systemImage: "waveform")
                        Button("Stop background run") { automation.stopRecentWork(.paused(.stopped)) }
                    } else if automation.catchUp.starting {
                        ProgressView("Starting background run…")
                    } else {
                        Button("Start a longer run (optional)") {
                            // A sync can start after this button was drawn.
                            guard automation.speechAccess(engine) == .ready else { return }
                            automation.catchUp.start(queued: queued)
                        }
                            .disabled(access != .ready)
                        if let notice = automation.catchUp.notice {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                        if access == .betweenClips {
                            Text("Transcription waits while Keeper syncs or checks storage. You can start a longer run when that finishes.")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if automation.catchUp.notice == nil {
                            Text("Keeper transcribes automatically, newest clips first. For a large backlog, you can request extra time while using other apps. Locking your iPhone or iOS limits can pause it.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if skipUnder > 0 {
                Button("Include replies under \(Int(skipUnder)) seconds") {
                    skipUnder = 0
                    automation.manualTranscriptSaved()
                    automation.retryRecent()
                }
            }
            if automation.backgroundUnavailable || UIApplication.shared.backgroundRefreshStatus != .available {
                Text("Background processing is limited. Check Background App Refresh and Low Power Mode in Settings.")
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
    }
}

/// Keep this outside the collapsed status rows. The storage reading, the last
/// visible conversation and an automatic save can all have different dates.
private struct FullPendantWarning: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperNavigation.self) private var navigation
    let latestDay: String?

    private var detail: String? {
        if let warning = engine.currentFormatWarning { return warning }
        if let stop = engine.lastOldestPageStop, let issue = stop.issue {
            return issue.explanation(page: stop.page)
        }
        if engine.autoFreeWaitingForUnlock {
            return "Keep your Pendant nearby and this iPhone unlocked for the storage check."
        }
        return engine.spaceStep?.title
    }

    var body: some View {
        if let date = engine.fullStorageObserved {
            Section {
                FullPendantMessage(checked: date, latestDay: latestDay, detail: detail)
                Button("View sync and storage") { navigation.openPendantSync() }
            }
        }
    }
}

struct FullPendantMessage: View {
    let checked: Date
    let latestDay: String?
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Pendant full at last check", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text("The Pendant may be unable to save new audio until it has space.")
            if let latestDay {
                Text("Latest saved conversation · \(latestDay)").bold()
            }
            if let detail { Text(detail) }
            Text("Storage checked \(checked.formatted(date: .abbreviated, time: .shortened))")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// Recompute relative times without restarting the conversation reader or
/// reusing the stricter unchanged-download timestamp as a freshness signal.
private struct PendantUpdateStatus: View {
    @Environment(SyncEngine.self) private var engine

    var body: some View {
        if let notice = engine.syncInterruptionNotice {
            Label(notice, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            if engine.phase == .idle, engine.canSync {
                Button("Retry sync now") { engine.syncNow() }
            }
        } else if engine.isBusy {
            VStack(alignment: .leading, spacing: 4) {
                Label(engine.todayTransferStatus ?? "Updating from your Pendant…", systemImage: "arrow.triangle.2.circlepath")
                    .monospacedDigit()
                if let step = engine.spaceStep {
                    Text(step.title).font(.footnote).foregroundStyle(.secondary)
                }
            }
        } else if let sync = engine.automation {
            if !sync.state.enabled {
                if sync.state.qualified {
                    Button("Turn on automatic sync") { engine.setAutomaticEnabled(true) }
                } else {
                    Label("Pull down for the first sync to start automatic updates.", systemImage: "arrow.down")
                }
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let due = sync.nextExpected.map { $0 <= context.date } ?? true
                    VStack(alignment: .leading, spacing: 6) {
                        if let missed = sync.state.lastUnreachable {
                            Label("Pendant out of range \(missed.formatted(.relative(presentation: .named)))",
                                  systemImage: "antenna.radiowaves.left.and.right.slash")
                        } else if sync.state.failures > 0 {
                            Label("Couldn’t sync. Next check \(engine.automaticExpectation)",
                                  systemImage: "exclamationmark.triangle")
                        } else if let last = sync.lastSuccessfulCheck {
                            Label("Pendant checked \(last.formatted(.relative(presentation: .named)))",
                                  systemImage: due ? "clock" : "checkmark.circle")
                        } else {
                            Label("Waiting for the first check", systemImage: "clock")
                        }
                        if due && engine.canSync {
                            Button("Check for new recordings") { engine.wakeAutomatic(.foreground) }
                        }
                    }
                }
            }
        }
    }
}

/// Shared by Today and the full dated history. The heading travels with
/// the first row so it is never stranded below the previous day.
struct TimelineDayRows: View {
    let group: TimelineDay
    let written: RecentConversation?
    let drafted: Set<String>

    var body: some View {
        ForEach(group.conversations) { row in
            conversation(row, heading: row.id == group.conversations.first?.id ? group.title : nil)
        }
        if !group.playback.isEmpty {
            DisclosureGroup {
                ForEach(group.playback) { row in conversation(row, heading: nil) }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    if group.conversations.isEmpty { dateHeading(group.title) }
                    Label("Likely playback · \(group.playback.count)", systemImage: "tv")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func dateHeading(_ title: String) -> some View {
        Text(verbatim: title).font(.title3.bold()).foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func conversation(_ row: RecentConversation, heading: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let heading { dateHeading(heading) }
            if row.notes == nil {
                Label("Private · \(row.start.formatted(date: .omitted, time: .shortened))", systemImage: "lock")
            } else if let anchor = row.passages.first?.anchor {
                NavigationLink(value: MeetingRoute(day: row.day, anchor: anchor)) {
                    VStack(alignment: .leading) {
                        ConversationRow(item: written?.fingerprint == row.fingerprint ? written ?? row : row)
                        #if KEEPER_AI_NETWORK
                        if drafted.contains(row.fingerprint) {
                            Label("Notes ready", systemImage: "doc.text").font(.caption).foregroundStyle(.tint)
                        }
                        #endif
                    }
                }
            }
        }
    }
}

private struct ConversationRow: View {
    let item: RecentConversation
    @State private var cue: MeetingCue?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.start.formatted(date: .omitted, time: .shortened) + " – " + item.end.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(verbatim: item.notes?.title ?? "Conversation").font(.headline)
            Text(verbatim: item.notes?.summary ?? "").font(.subheadline).lineLimit(3).foregroundStyle(.secondary)
            if let cue {
                Label(cue.text, systemImage: cue.action ? "checklist" : "flag")
                    .font(.subheadline).lineLimit(2).foregroundStyle(.tint)
            }
            let clips = item.clipCount
            if clips > 1 { Text("\(clips) clips grouped").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 4)
        .task(id: item.fingerprint) {
            cue = nil
            let cues = await MeetingCue.find(in: item)
            if !Task.isCancelled { cue = cues.first(where: \.action) ?? cues.first }
        }
    }
}

struct MeetingDetail: View {
    let store: TranscriptStore
    let route: MeetingRoute
    let play: (String, TimeInterval) -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(KeeperAutomation.self) private var automation
    @State private var meeting: RecentConversation?
    @State private var excerpt: ConversationExcerpt?
    @State private var loaded: MeetingRead?
    @State private var failed = false
    @State private var retry = 0

    private var read: MeetingRead {
        let state = KeeperAIState.shared
        return MeetingRead(active: phase == .active && state.privacyReadable && KeeperMedia.isUnlocked,
                           revision: state.privacyRevision, refresh: retry,
                           ready: automation.media?.privacyReadyRevision ?? -1)
    }

    var body: some View {
        let key = read
        Group {
            if !key.active {
                ContentUnavailableView("Unlock Keeper", systemImage: "lock")
            } else if failed, excerpt == nil {
                ContentUnavailableView {
                    Label("Conversation unavailable", systemImage: "lock")
                } description: {
                    Text("Keeper needs to check the recording and its Private marks before showing it.")
                } actions: {
                    Button("Check again") { retry &+= 1 }
                }
            } else if let meeting, loaded == key {
                MeetingPage(store: store, item: meeting, play: play)
                    .id(meeting.fingerprint)
            } else if let excerpt, loaded == key {
                // Read-only during the first, bounded check. The full day's
                // privacy decision is required for all follow-up actions.
                List {
                    Section {
                        ForEach(excerpt.passages.indices, id: \.self) { i in
                            let passage = excerpt.passages[i]
                            VStack(alignment: .leading, spacing: 5) {
                                Text(passage.start.formatted(date: .omitted, time: .shortened))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(verbatim: passage.text)
                            }
                        }
                    } header: {
                        Text("Saved excerpt")
                    } footer: {
                        if failed {
                            Text("This saved clip is available. Keeper couldn’t verify the full conversation yet.")
                        } else {
                            Text("You can read this clip while Keeper checks the full conversation and playback.")
                        }
                    }
                    if failed { Button("Check full conversation again") { retry &+= 1 } }
                }
            } else {
                ProgressView("Opening conversation")
            }
        }
        .navigationTitle("Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: key) {
            meeting = nil
            if !key.active || loaded?.revision != key.revision { excerpt = nil }
            failed = false
            guard key.active else { return }
            // Do this before subscribing. The single writer may be busy with
            // a large daily export, index rebuild, or a different recording.
            let initial = try? await Meetings.opening(store: store, route: route, index: automation.media?.index)
            guard !Task.isCancelled, read == key else { return }
            excerpt = initial
            loaded = key
            var first = true
            for await _ in await store.updates(includeStatus: false, on: route.day) {
                guard !Task.isCancelled, read == key else { return }
                do {
                    let index = automation.media?.index
                    if !first, meeting == nil {
                        excerpt = nil
                        let fresh = try? await Meetings.opening(store: store, route: route, index: index)
                        guard !Task.isCancelled, read == key else { return }
                        excerpt = fresh
                        loaded = key
                        failed = false
                    }
                    first = false
                    guard index != nil else { failed = true; continue }
                    let reader = try await Meetings.reader(store)
                    guard !Task.isCancelled, read == key else { return }
                    // Newest-first recognition can prepend clips to this meeting, changing its ID.
                    // Follow the passage that was tapped only while it is still readable.
                    let value = try await reader.conversation(on: route.day, containing: route.anchor)
                    guard !Task.isCancelled, read == key else { return }
                    meeting = value
                    excerpt = nil
                    loaded = key
                    failed = value == nil
                } catch {
                    guard !Task.isCancelled, read == key else { return }
                    meeting = nil
                    excerpt = nil
                    let fresh = try? await Meetings.opening(store: store, route: route, index: automation.media?.index)
                    guard !Task.isCancelled, read == key else { return }
                    excerpt = fresh
                    loaded = key
                    failed = true
                }
            }
        }
    }
}

private struct MeetingAction: Identifiable {
    let id = UUID()
    let text: String
    let lists: [TodoList]
}

private struct MeetingPage: View {
    let store: TranscriptStore
    let item: RecentConversation
    let play: (String, TimeInterval) -> Void
    @Environment(KeeperRemindersService.self) private var reminders
    @State private var summary: RecentConversation?
    @State private var action: MeetingAction?
    @State private var question = ""
    @State private var asked = ""
    @State private var reply = ""
    @State private var hits: [Int] = []
    @State private var asking = false
    @State private var askID = 0
    @State private var message: String?
    @State private var selectedSpeaker: SpeakerPassage?
    @State private var transfer: Transfer?
    @State private var preparing = false
    @State private var transferTask: Task<Void, Never>?
    @State private var share: ShareRequest?
    @State private var editor: ShareRequest?
    @State private var cues: [MeetingCue] = []
    #if KEEPER_AI_NETWORK
    @AppStorage("keeper.meetingAutomation.lastSave") private var lastSave: Double = 0
    @State private var shortcutDraft: String?
    #endif

    private enum Transfer: String, Identifiable {
        case copy = "Copy", share = "Share", writing = "Open in Writing Tools"
        var id: String { rawValue }
        var explanation: String {
            switch self {
            case .copy: "Other apps can read your clipboard for 10 minutes. Paste it into ChatGPT or Codex."
            case .share: "The app you choose can keep a copy. Review the transcript before sharing."
            case .writing: "Releases an editable copy to the system editor. If you use Compose with ChatGPT, your text can be sent to OpenAI. Your ChatGPT account settings apply."
            }
        }
    }

    var body: some View {
        List {
            if let notes = (summary ?? item).notes {
                Section {
                    Text(verbatim: notes.title).font(.title2.bold())
                    Text(verbatim: notes.summary)
                    ForEach(notes.topics.indices, id: \.self) { index in
                        let topic = notes.topics[index]
                        Button { play(topic.anchor.recordingID, topic.anchor.offset) } label: {
                            Label(topic.title, systemImage: "play.circle")
                        }
                    }
                } header: {
                    Text(item.start.formatted(date: .abbreviated, time: .shortened) + " – " + item.end.formatted(date: .omitted, time: .shortened))
                } footer: {
                    Text((summary ?? item).modelWritten ? "On-device summary · Check against the transcript." : "Highlights from the transcript")
                }
            }
            MeetingTranscript(item: item, play: play) { speaker in
                selectedSpeaker = speaker
            }
            #if KEEPER_AI_NETWORK
            if let shortcutDraft, item.notes != nil {
                Section {
                    Text(verbatim: shortcutDraft)
                } header: {
                    Label("Meeting notes", systemImage: "doc.text")
                } footer: {
                    Text("Draft from your shortcut. Check the names, dates and decisions against the transcript.")
                }
            }
            #endif
            if KeeperFeatures.selectedMeeting {
                Section("Work with this meeting") {
                    if #available(iOS 18.2, *), UIWritingToolsCoordinator.isWritingToolsAvailable {
                        Button { transfer = .writing } label: {
                            Label("Use ChatGPT in Writing Tools…", systemImage: "pencil.and.scribble")
                        }
                    }
                    Button { transfer = .copy } label: { Label("Copy meeting prompt and transcript", systemImage: "doc.on.doc") }
                    Button { transfer = .share } label: { Label("Share meeting…", systemImage: "square.and.arrow.up") }
                    if preparing { ProgressView("Checking the transcript") }
                    if let message { Text(message).font(.footnote) }
                }.disabled(preparing)
            }
            questions
            let decisions = cues.filter { !$0.action }
            if !decisions.isEmpty {
                Section("Possible decisions") {
                    ForEach(decisions) { cue in passage(cue.index, text: cue.text) }
                }
            }
            let actions = cues.filter(\.action)
            if !actions.isEmpty {
                Section {
                    ForEach(actions) { cue in
                        VStack(alignment: .leading, spacing: 8) {
                            passage(cue.index, text: cue.text)
                            Button("Make a Keeper reminder…") {
                                Task {
                                    guard let todos = await reminders.open(), let lists = try? await todos.book.lists() else {
                                        message = "Couldn’t open Keeper reminders."
                                        return
                                    }
                                    action = MeetingAction(text: cue.text, lists: lists)
                                }
                            }.buttonStyle(.borderless)
                        }
                    }
                } header: { Text("Suggested follow-ups") } footer: {
                    Text("Review the wording and due date before saving. A saved reminder is your own separate copy in Keeper.")
                }
            }
            if let notes = (summary ?? item).notes {
                Section {
                    DisclosureGroup("Follow-up draft") {
                        Text(verbatim: MeetingCue.draft(notes: notes, cues: cues))
                    }
                } footer: {
                    Text("Check the quoted details before using this draft. Nothing is sent automatically.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .modifier(SpeakerLabels(selected: $selectedSpeaker))
        #if KEEPER_AI_NETWORK
        .task(id: lastSave) {
            shortcutDraft = item.notes == nil ? nil : MeetingShortcuts.draft(for: item.fingerprint)
        }
        #endif
        .task {
            cues = await MeetingCue.find(in: item)
            guard !Task.isCancelled, !item.modelWritten, let reader = try? await Meetings.reader(store) else { return }
            let value = try? await reader.summarize(item, with: Meetings.writer())
            if !Task.isCancelled { summary = value }
        }
        .task(id: askID) {
            guard askID > 0 else { return }
            let query = asked
            let previous = reply
            reply = ""
            let search = Task.detached(priority: .userInitiated) { [item] in item.matches(query) }
            let matches = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
            guard !Task.isCancelled else { return }
            hits = matches
            let reader = try? await Meetings.reader(store)
            let result = try? await reader?.answer(query, about: item, with: Meetings.writer(), previous: previous)
            guard !Task.isCancelled else { return }
            asking = false
            reply = result ?? (hits.isEmpty ? "No on-device answer or matching words. Try a name or phrase from the meeting." :
                                "An on-device answer isn’t available. Here are the closest transcript passages.")
        }
        .sheet(item: $action) { draft in
            RemindersNewSheet(lists: draft.lists, list: TodoList.defaultID, initialText: draft.text) { reminders.changed() }
        }
        .alert(item: $transfer) { choice in
            Alert(title: Text("\(choice.rawValue) this conversation?"),
                  message: Text("Includes the transcript and a prompt for notes, actions and a follow-up email. " + choice.explanation),
                  primaryButton: .default(Text(choice.rawValue)) { send(choice) }, secondaryButton: .cancel())
        }
        .sheet(item: $share) { request in
            MeetingShare(request: request) { message = "The conversation changed. Share again from Today." }
        }
        .sheet(item: $editor) { request in
            if #available(iOS 18.2, *) { MeetingEditor(request: request) }
        }
        .onDisappear { transferTask?.cancel() }
    }

    private var questions: some View {
        Section {
            TextField("What did we agree to?", text: $question, axis: .vertical).lineLimit(1...4)
            Button(asking ? "Checking…" : "Ask about this meeting") {
                asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
                question = ""
                asking = true
                askID &+= 1
            }.disabled(asking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !asked.isEmpty {
                Text(verbatim: asked).font(.headline)
                if asking { ProgressView() } else { Text(verbatim: reply) }
                ForEach(hits, id: \.self) { index in passage(index, text: item.passages[index].text) }
            }
        } header: { Text("Ask on this iPhone") } footer: {
            Text("Uses selected excerpts with Apple Intelligence when available. Tap a time to hear the original.")
        }
    }

    private func passage(_ index: Int, text: String) -> some View {
        PassageLink(line: item.passages[index], number: index + 1, text: text, play: play)
    }

    private func send(_ choice: Transfer) {
        guard !preparing else { return }
        message = nil
        preparing = true
        let epoch = PrivacyEpoch.shared.value
        transferTask = Task {
            defer { preparing = false }
            do {
                guard let privacy = KeeperPrivacy.shared else { throw HandoffRefusal.stale }
                let reader = try await Meetings.reader(store)
                let rows = try await reader.recent(on: item.day)
                guard let current = rows.first(where: { $0.id == item.id && $0.fingerprint == item.fingerprint }),
                      current.notes != nil, !current.passages.isEmpty else { throw HandoffRefusal.stale }
                let day = try await KeeperTranscriptReader(store: store).passages(onDay: current.day)
                let lines = current.passages.map {
                    MeetingHandoff.Line(id: $0.recordingID, offset: $0.offset, date: $0.start, text: $0.text)
                }
                let composer = HandoffComposer(keeperMarks: privacy.exportMarks, versions: KeeperTranscriptVersions(),
                                               timeZone: await store.timeZone, exportEnabled: KeeperFeatures.selectedMeeting)
                let checked = try await MeetingHandoff.prepare(lines: lines, day: day, readAt: epoch, composer: composer)
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active, KeeperMedia.isUnlocked,
                      let text = checked.currentText() else { throw HandoffRefusal.stale }
                switch choice {
                case .copy:
                    UIPasteboard.general.setItems([["public.utf8-plain-text": text]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                    message = "Copied on this iPhone for 10 minutes. Paste in ChatGPT or Codex."
                case .share:
                    share = ShareRequest(checked: checked)
                case .writing:
                    editor = ShareRequest(checked: checked)
                }
            } catch HandoffRefusal.tooLarge {
                message = "This conversation is too long to share in full. Nothing was sent."
            } catch {
                message = "Nothing sent. Only current, verified transcripts without Private audio can leave Keeper."
            }
        }
    }
}

/// The list sees one row per passage, with a bounded first batch. Searching
/// always covers the entire conversation and leaves playback positions intact.
private struct MeetingTranscript: View {
    let item: RecentConversation
    let play: (String, TimeInterval) -> Void
    let select: (SpeakerPassage) -> Void
    @State private var expanded = true
    @State private var query = ""
    @State private var completed = ""
    @State private var hits: [Int] = []
    @State private var limit = MeetingTranscript.batch
    private static let batch = 80

    var body: some View {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = hits
        let count = phrase.isEmpty ? item.passages.count : results.count
        let shown = min(limit, count)
        Section {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Text("Transcript · \(item.passages.count) passages").font(.headline)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Find in transcript", text: $query)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                        }.buttonStyle(.borderless).accessibilityLabel("Clear search")
                    }
                }
                if !phrase.isEmpty && completed != phrase {
                    ProgressView("Finding passages")
                } else {
                    if !phrase.isEmpty {
                        Text(count == 0 ? "No matching passages" : "\(count) matching \(count == 1 ? "passage" : "passages")")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(0..<shown, id: \.self) { position in
                        let index = phrase.isEmpty ? position : results[position]
                        let line = item.passages[index]
                        VStack(alignment: .leading, spacing: 0) {
                            PassageLink(line: line, number: index + 1, text: line.text, play: play)
                            SpeakerButton(passage: SpeakerPassage(recordingID: line.recordingID,
                                start: line.offset, end: line.endOffset, text: line.text), select: select)
                        }
                    }
                    if shown < count {
                        Button("Show more passages") { limit = shown + Self.batch }
                            .id(shown)
                            .onAppear { limit = shown + Self.batch }
                    }
                }
            }
        }
        .task(id: phrase) {
            limit = Self.batch
            guard !phrase.isEmpty else { hits = []; completed = ""; return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let result = await item.find(phrase)
            guard !Task.isCancelled else { return }
            hits = result
            completed = phrase
        }
    }
}

private struct PassageLink: View {
    let line: SpokenPassage
    let number: Int
    let text: String
    let play: (String, TimeInterval) -> Void

    var body: some View {
        Button { play(line.recordingID, line.offset) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("[\(number)]  " + line.start.formatted(date: .omitted, time: .standard), systemImage: "play.circle")
                    .font(.caption.monospacedDigit())
                Text(verbatim: text).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
        }.buttonStyle(.borderless)
    }
}

private struct MeetingCue: Identifiable, Sendable {
    let index: Int
    let text: String
    let action: Bool
    var id: String { text }

    static func draft(notes: ConversationNotes, cues: [MeetingCue]) -> String {
        var blocks = ["Hi everyone,\n\nThanks for the conversation. Here’s what I took away.", notes.summary]
        if !cues.isEmpty {
            blocks.append("A few points to confirm\n" + cues.prefix(8).map { "• " + $0.text }.joined(separator: "\n"))
        }
        blocks.append("Please send any corrections and confirm who will take each next step and by when.")
        return blocks.joined(separator: "\n\n")
    }

    static func find(in meeting: RecentConversation) async -> [MeetingCue] {
        guard !meeting.possiblePlayback else { return [] }
        var found: [MeetingCue] = []
        var seen: Set<String> = []
        for (index, passage) in meeting.passages.enumerated() {
            if Task.isCancelled { break }
            for sentence in TodoExtraction.sentences(in: passage.text) where seen.insert(sentence).inserted {
                guard MeetingSignal.hasActionDetail(sentence) else { continue }
                let decision = ["we agreed", "we decided", "we approved", "the decision is", "we settled on"]
                    .contains { sentence.localizedCaseInsensitiveContains($0) }
                let action = ExtractiveActionItems.isAction(sentence)
                if decision || action { found.append(MeetingCue(index: index, text: sentence, action: action)) }
            }
        }
        return found
    }
}

private struct ShareRequest: Identifiable, Sendable {
    let id = UUID()
    let checked: MeetingHandoff
}

/// An explicit hand-off to iOS. No account access, URL, pasteboard write or automatic submission.
/// This working copy never writes back to the transcript or to the conversation cache.
@available(iOS 18.2, *)
private struct MeetingEditor: View {
    let request: ShareRequest
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var opened = false
    @State private var selection: TextSelection?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if opened {
                    Text("Select the text, open Writing Tools, then choose Compose. Ask ChatGPT to follow the prompt above the transcript.")
                    Text("Copy any results you want to keep before closing.")
                        .font(.footnote).foregroundStyle(.secondary)
                    #if KEEPER_AI_NETWORK
                    NavigationLink("Connect a ChatGPT account") {
                        List { ChatGPTAccountGuide() }
                            .navigationTitle("Connect ChatGPT")
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    #endif
                    TextEditor(text: $draft, selection: $selection)
                        .writingToolsBehavior(.complete)
                        .accessibilityLabel("Meeting prompt and editable transcript copy")
                } else {
                    ContentUnavailableView("Meeting unavailable", systemImage: "lock",
                        description: Text("Reopen the conversation and check the transcript."))
                }
            }
            .padding()
            .navigationTitle("Writing Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Select all") { selection = TextSelection(range: draft.startIndex..<draft.endIndex) }
                        .disabled(!opened || draft.isEmpty)
                }
            }
            .onAppear {
                guard !opened, KeeperMedia.isUnlocked, let text = request.checked.currentText() else { return }
                draft = text
                opened = true
            }
        }
    }
}

/// Supply bytes only when requested. A refusal is an error, never an empty clipboard item.
private struct MeetingShare: UIViewControllerRepresentable {
    let request: ShareRequest
    let refused: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let provider = NSItemProvider()
        let checked = request.checked
        let fail = refused
        provider.registerDataRepresentation(forTypeIdentifier: "public.utf8-plain-text", visibility: .all) { @Sendable finish in
            guard let text = checked.currentText() else {
                finish(nil, HandoffRefusal.stale)
                Task { @MainActor in fail() }
                return nil
            }
            finish(Data(text.utf8), nil)
            return nil
        }
        let controller = UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: [provider]))
        controller.excludedActivityTypes = [.copyToPasteboard]
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
