import PendantTranscriptsUI
import SwiftUI

struct SyncTab: View {
    @Environment(SyncEngine.self) private var engine
    @State private var confirmingBacklogFree = false
    @State private var confirmingAutoFree = false

    var body: some View {
        NavigationStack {
            List {
                if engine.phase == .idle, engine.recoveryNeeded || engine.journalProblem != nil {
                    Section {
                        Label(engine.journalProblem ?? "The last sync was interrupted. The Pendant may still be sending pages. Stop it before syncing again.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        if engine.journalProblem != nil {
                            Button("Retry") { engine.reloadJournal(); engine.launch() }
                        } else {
                            Button("Stop interrupted sync") { engine.stopInterruptedSync() }
                            Button("Check on a fresh connection") { engine.checkOnFreshConnection() }
                        }
                    }
                }

                Section("Pendant") {
                    if let pendant = engine.pendant {
                        LabeledContent(pendant.name, value: "…" + pendant.id.uuidString.suffix(6))
                        PendantStatusRows()
                    } else {
                        Text("No Pendant chosen yet.").foregroundStyle(.secondary)
                    }
                    if engine.phase == .choosing {
                        if engine.recoveryNeeded { Text("Identify the original recorder").bold() }
                        if engine.candidates.isEmpty {
                            HStack { ProgressView(); Text("Searching…") }
                        }
                        ForEach(engine.candidates.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                            if engine.recoveryNeeded {
                                Button("Identify \(engine.candidates[id] ?? "Pendant") · \(id.uuidString) as the original") {
                                    engine.identifyOriginalRecorder(id)
                                }
                            } else {
                                Button("\(engine.candidates[id] ?? "Pendant") · …\(id.uuidString.suffix(6))") { engine.choose(id) }
                            }
                        }
                    } else if engine.phase == .idle, engine.pendant != nil {
                        Button("Choose a different Pendant") { engine.chooseDifferentPendant() }
                            .disabled(engine.recoveryNeeded || engine.storagePending || !engine.canSync)
                    }
                }

                if let auto = engine.automation {
                    Section {
                        Toggle("Automatic sync: \(auto.state.enabled ? "On" : "Off")", isOn: Binding(
                            get: { auto.state.enabled }, set: { engine.setAutomaticEnabled($0) }))
                            .disabled(!auto.state.qualified)
                        if !auto.state.qualified {
                            Text("Complete a manual sync to turn on automatic sync.").font(.footnote)
                        }
                        LabeledContent("Last automatic sync", value: auto.state.lastAutomatic?.formatted() ?? "None yet")
                        if auto.state.enabled, let missed = auto.state.lastUnreachable {
                            LabeledContent("Pendant not in range", value: missed.formatted())
                        }
                        if auto.state.enabled {
                            LabeledContent("Next expected", value: engine.automaticExpectation)
                        }
                        Toggle("Remind me to reopen Keeper", isOn: Binding(
                            get: { auto.state.reopenReminderEnabled == true }, set: { auto.setReopenReminderEnabled($0) }))
                        if auto.state.reopenReminderEnabled == true {
                            Text("Get a notification after \(AutoSyncScheduler.reopenReminderHours) hours away from Keeper without a confirmed sync.")
                                .font(.footnote)
                        }
                        LabeledContent("Pendant storage used", value: AutoSyncScheduler.storageUsedLabel(
                            fraction: auto.state.storageFraction, observed: auto.state.storageObserved))
                        Toggle("Automatic storage freeing", isOn: Binding(
                            get: { engine.autoFreeAfterSync },
                            set: { next in
                                if next { confirmingAutoFree = true } else { engine.setAutoFreeAfterSync(false) }
                            }
                        ))
                        .disabled(!engine.canToggleAutoFreeAfterSync)
                        .confirmationDialog("Turn on automatic storage freeing?", isPresented: $confirmingAutoFree) {
                            Button("Turn on automatic freeing", role: .destructive) { engine.setAutoFreeAfterSync(true) }
                        } message: {
                            Text("After each complete sync saves recordings to this iPhone, Keeper will automatically free older archived pages on your Pendant, always keeping the newest 64 pages.")
                        }
                        Toggle("Daily audio summary", isOn: Binding(get: { auto.state.dailyEnabled },
                            set: { auto.setDailyEnabled($0, now: Date()) }))
                            .disabled(!auto.state.qualified)
                    } footer: {
                        Text("Keep Keeper installed and leave Limitless closed. If you force-quit Keeper from the app switcher, open it again to resume automatic sync. iOS chooses background wake times.")
                    }
                }

                Section("Sync") {
                    Text(engine.syncStatusMessage).font(.callout)
                    if let progress = engine.displayedProgress, engine.phase != .idle || progress.received > 0 {
                        ProgressRows(progress: progress, running: engine.phase != .idle)
                    }
                    if let freeing = engine.backlogFreeingProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: Double(min(freeing.freed, max(1, freeing.target))), total: Double(max(1, freeing.target)))
                            Text("Freeing archived pages: \(freeing.freed.formatted()) of \(freeing.target.formatted())"
                                 + (freeing.percentFree.map { " (\($0)% free on Pendant)" } ?? ""))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if engine.exporting {
                        VStack(alignment: .leading, spacing: 6) {
                            if let exp = engine.exportProgress, exp.total > 0 {
                                ProgressView(value: Double(min(exp.completed, exp.total)), total: Double(exp.total))
                                Text("\(exp.stage) \(exp.completed.formatted()) of \(exp.total.formatted()) pages")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                HStack {
                                    ProgressView()
                                    Text(engine.exportProgress?.stage ?? "Exporting archive…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Button("Cancel export", role: .destructive) { engine.cancelExport() }
                                .font(.caption)
                        }
                    }
                    if engine.phase == .idle {
                        Button {
                            engine.syncNow()
                        } label: {
                            Label("Sync now", systemImage: "arrow.down.circle.fill").font(.headline)
                        }
                        .disabled(!engine.canSync)
                        if engine.summary.pages > 64 {
                            Button {
                                confirmingBacklogFree = true
                            } label: {
                                Label("Free archived pages on Pendant", systemImage: "trash.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!engine.canFreeArchivedBacklog)
                            .confirmationDialog("Free archived pages on Pendant?", isPresented: $confirmingBacklogFree) {
                                Button("Free archived pages", role: .destructive) { engine.freeArchivedPendantStorage() }
                            } message: {
                                Text("Deletes pages on your Pendant that are already saved in this iPhone’s archive, keeping the newest 64 pages on the Pendant. Runs in safe chunks and reconnects automatically if Bluetooth pauses.")
                            }
                        }
                    } else if [.choosing, .finding, .connecting, .checkingStatus, .receiving].contains(engine.phase)
                                || engine.isFreeingBacklog {
                        Button("Stop", role: .destructive) { engine.cancel() }
                    } else {
                        HStack { ProgressView(); Text("Finishing safely…").foregroundStyle(.secondary) }
                    }
                    if engine.diskFull && engine.phase == .idle {
                        Button("Retry after freeing space") { engine.retryAfterFreeingSpace() }
                    }
                    if engine.ioFaulted && engine.phase == .idle {
                        if engine.recoveringArchive {
                            HStack { ProgressView(); Text("Recovering archive…").foregroundStyle(.secondary) }
                        } else {
                            Button("Recover archive") { engine.retryAfterIOFault() }
                        }
                    }
                    if let problem = engine.libraryProblem, problem != engine.syncStatusMessage {
                        Text(problem).foregroundStyle(.red)
                    }
                    if (engine.libraryProblem != nil || engine.archivePausedUnlocked), engine.phase == .idle {
                        Button("Retry opening archive") { engine.retryArchivePreparation() }
                    }
                }

                if !engine.outstanding.isEmpty {
                    Section("Outstanding pages from saved windows") {
                        ForEach(engine.outstanding) { saved in
                            Text("Recorder …\(saved.peripheral.uuidString.suffix(6)), session \(saved.window.session): "
                                 + saved.gaps.map(\.label).joined(separator: ", "))
                        }
                    }
                }
                if let last = engine.lastOutcome {
                    Section("Last sync") {
                        LabeledContent("Finished", value: last.finished.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Result", value: last.result.label)
                        if let window = last.window {
                            LabeledContent("Pendant pages", value: "\(window.oldest)–\(window.newest)")
                        }
                        if last.result != .interrupted {
                            LabeledContent("New pages", value: last.newPages.formatted())
                            LabeledContent("Already archived", value: last.replayed.formatted())
                            if last.missing > 0 { LabeledContent("Still to download", value: last.missing.formatted()) }
                            if last.conflicts > 0 { LabeledContent("Kept for review", value: last.conflicts.formatted()) }
                            if last.unverified > 0 { LabeledContent("Unverified", value: last.unverified.formatted()) }
                        }
                        if !last.note.isEmpty { Text(last.note).font(.footnote).foregroundStyle(.secondary) }
                    }
                }

                Section {
                    Text("Sync copies recordings to this iPhone. Archive shows whether storage freeing is enabled.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(KeeperAppName.display)
        }
    }
}

/// The Pendant card: battery from the standard Battery Service and signal from `readRSSI`, read on the open link
/// only while this is on screen with Keeper in the foreground, and only while the sync engine is idle (the last
/// values stay meanwhile). "—" when nothing is connected or a read fails. Read-only; sync is untouched.
private struct PendantStatusRows: View {
    @Environment(PendantLinkStatus.self) private var link
    @Environment(SyncEngine.self) private var engine
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        LabeledContent("Battery", value: link.batteryLabel)
            .accessibilityValue(link.batteryLabel == PendantLinkText.unread ? "Not available" : link.batteryLabel)
            // Restarted on every scene change; SwiftUI doesn't cancel a task when Keeper goes to the background.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled, scenePhase == .active {
                    link.tick(engineIdle: engine.linkReadsAllowed)
                    try? await Task.sleep(for: .seconds(PendantLinkSchedule.tick))
                }
            }
            // A new link, or a sync just ended: read now rather than at the next tick (the schedule rate-limits).
            .onChange(of: link.connected) { readNowIfActive() }
            .onChange(of: engine.linkReadsAllowed) { readNowIfActive() }
        LabeledContent("Signal", value: link.signalLabel)
            .accessibilityValue(link.signalLabel == PendantLinkText.unread ? "Not available" : link.signalLabel)
        if !link.connected {
            Text("Battery and signal show while the Pendant is connected.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readNowIfActive() {
        guard scenePhase == .active else { return }
        link.tick(engineIdle: engine.linkReadsAllowed)
    }
}

private struct ProgressRows: View {
    let progress: SyncEngine.Progress
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.fraction)
            Text("\(progress.received.formatted()) of \(progress.window.count.formatted()) pages")
                .font(.subheadline.monospacedDigit())
            HStack {
                if let rate = progress.rate {
                    Text(String(format: "%.1f pages/s", rate))
                }
                if running, let remaining = progress.remainingSeconds {
                    Text("· about \(Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))) left")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            Text("\(progress.newPages.formatted()) new · \(progress.replayed.formatted()) already archived"
                 + (progress.conflicts > 0 ? " · \(progress.conflicts) kept for review" : "")
                 + (progress.unverified > 0 ? " · \(progress.unverified) unverified" : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct ArchiveTab: View {
    @Environment(SyncEngine.self) private var engine
    @Environment(KeeperAutomation.self) private var automation
    @AppStorage("keeper.transcription.minimumDurationSeconds") private var minTranscriptionSeconds: Double = 3

    var body: some View {
        NavigationStack {
            List {
                Section("On this iPhone") {
                    LabeledContent("Pages archived", value: engine.summary.pages.formatted())
                    LabeledContent("Days covered", value: engine.summary.days.count.formatted())
                    LabeledContent("Hours (approx.)", value: String(format: "%.1f", Double(engine.summary.pages) * 1.4 / 3600))
                    LabeledContent("Archive", value: engine.libraryProblem == nil
                                   ? engine.archiveSetupMessage ?? engine.summary.state : "Unavailable")
                    if engine.ioFaulted && engine.phase == .idle {
                        if engine.recoveringArchive {
                            HStack { ProgressView(); Text("Recovering archive…").foregroundStyle(.secondary) }
                        } else {
                            Button("Recover archive") { engine.retryAfterIOFault() }
                        }
                        if let detail = engine.lastFaultDetail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    } else if engine.archivePausedUnlocked && engine.phase == .idle {
                        Button("Retry opening archive") { engine.retryArchivePreparation() }
                        if let detail = engine.lastFaultDetail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                if let storage = engine.storage {
                    StorageOffloadSection(storage: storage, revision: engine.storageRevision) {
                        engine.exportArchive(documents: .documentsDirectory, complete: true)
                    }
                }
                StorageFreeingSettings(autoFreeAfterSync: engine.autoFreeAfterSync,
                                       canToggleAutoFree: engine.canToggleAutoFreeAfterSync,
                                       hasPassedTrial: engine.storageTrialPassed, pending: engine.storagePending,
                                       ownerWantsAutomatic: engine.ownerWantsStorageFreeing,
                                       canStartTrial: engine.canStartStorageTrial,
                                       canFreeBacklog: engine.canFreeArchivedBacklog,
                                       isFreeingBacklog: engine.isFreeingBacklog,
                                       backlogFreed: engine.backlogFreeingProgress?.freed,
                                       backlogTarget: engine.backlogFreeingProgress?.target,
                                       backlogPercentFree: engine.backlogFreeingProgress?.percentFree,
                                       notice: engine.storageFreeingNotice,
                                       setAutoFree: engine.setAutoFreeAfterSync,
                                       setAutomatic: engine.setAutomaticStorageFreeing,
                                       startTrial: engine.startStorageTrial,
                                       startBacklogFree: engine.freeArchivedPendantStorage,
                                       stopBacklogFree: engine.cancel)
                if engine.summary.hasEvidence {
                    Section("Needs review") {
                        if engine.summary.conflictFiles > 0 {
                            LabeledContent("Differing replays", value: engine.summary.conflictFiles.formatted())
                        }
                        if engine.summary.unverifiedFiles > 0 {
                            LabeledContent("Unverified pages", value: engine.summary.unverifiedFiles.formatted())
                        }
                        if engine.summary.quarantinedFiles > 0 {
                            LabeledContent("Quarantined", value: engine.summary.quarantinedFiles.formatted())
                        }
                        if engine.summary.recoveredPendingFiles > 0 {
                            LabeledContent("Interrupted writes", value: engine.summary.recoveredPendingFiles.formatted())
                        }
                        NavigationLink("Inspect & manage review files") {
                            EvidenceReviewView()
                        }
                        Text("Exports include interrupted writes under recovery/pending/ and review pages under evidence/.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !engine.summary.days.isEmpty {
                    Section("Days") {
                        ForEach(engine.summary.days.reversed()) { day in
                            LabeledContent(day.day, value: "\(day.pages.formatted()) pages")
                        }
                    }
                }
                Section("Automatic transcription") {
                    if let store = automation.media?.transcripts {
                        AutoTranscriptionStatusView(store: store)
                    }
                    Picker("Skip short clips", selection: $minTranscriptionSeconds) {
                        Text("Off").tag(0.0)
                        Text("Under 3s").tag(3.0)
                        Text("Under 5s").tag(5.0)
                        Text("Under 10s").tag(10.0)
                    }
                    .onChange(of: minTranscriptionSeconds) { _, _ in
                        if let library = engine.library { automation.schedule(in: library) }
                    }
                    if let problem = automation.problem ?? engine.libraryProblem {
                        Text(problem).font(.footnote)
                        Button("Retry") {
                            if engine.ioFaulted { engine.retryAfterIOFault() }
                            else if engine.libraryProblem != nil || engine.archivePausedUnlocked { engine.retryArchivePreparation() }
                            else if let library = engine.library { automation.schedule(in: library) }
                        }
                    } else if automation.media?.transcripts == nil {
                        ProgressView(engine.archiveSetupMessage ?? "Opening transcript library")
                    }
                }
                if #available(iOS 26, *) {
                    Section("Speech model") { SpeechModelStatusView() }
                }
                Section("Export") {
                    if engine.exporting {
                        VStack(alignment: .leading, spacing: 6) {
                            if let exp = engine.exportProgress, exp.total > 0 {
                                ProgressView(value: Double(min(exp.completed, exp.total)), total: Double(exp.total))
                                Text("\(exp.stage) \(exp.completed.formatted()) of \(exp.total.formatted()) pages")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                HStack {
                                    ProgressView()
                                    Text(engine.exportProgress?.stage ?? "Exporting archive…")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("Cancel export", role: .destructive) { engine.cancelExport() }
                    } else {
                        Button(exportLabel) {
                            engine.exportArchive(documents: .documentsDirectory)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(engine.phase != .idle || engine.maintainingStorage || !engine.summary.canExport)
                    }
                    if let message = engine.exportMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(message.hasPrefix("Export failed") ? Color.red : Color.secondary)
                    }
                    Text("Copies local pages, the ledger and manifests to Files › On My iPhone › \(KeeperAppName.display) › Exports. The manifest lists originals held in iCloud Drive.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink("AI settings") { AISettingsDestination() }
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                    NavigationLink("About") { AboutView() }
                }
            }
            .navigationTitle("Archive")
            .refreshable { engine.refreshSummary() }
            .onAppear { engine.refreshSummary() }
        }
    }

    private var exportLabel: String {
        if engine.summary.hasOnlyReceipts { return "Export receipt report" }
        return engine.summary.pages == 0 && engine.summary.hasEvidence ? "Export evidence only" : "Export archive"
    }
}

extension SyncOutcome.Result {
    var label: String {
        switch self {
        case .complete: "Complete"
        case .incomplete: "Partial — sync again to continue"
        case .interrupted: "Interrupted, then stopped safely"
        }
    }
}

/// Builds AI settings only when it is opened. A `NavigationLink` makes its destination as soon as the
/// Archive tab is drawn, and AI settings makes `AIServices`, which reads the usage ledger and the
/// activity log; those are read the first time an AI feature is used, never just by showing a tab.
private struct AISettingsDestination: View {
    var body: some View { AISettingsView() }
}

private struct EvidenceReviewView: View {
    @Environment(SyncEngine.self) private var engine
    @State private var review: KeeperArchive.ReviewEvidenceSummary?
    @State private var confirmingClear = false

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Unverified pages", value: (review?.unverifiedCount ?? engine.summary.unverifiedFiles).formatted())
                LabeledContent("Differing replays", value: (review?.conflictCount ?? engine.summary.conflictFiles).formatted())
                LabeledContent("Quarantined", value: (review?.quarantineCount ?? engine.summary.quarantinedFiles).formatted())
                LabeledContent("Interrupted writes", value: (review?.pendingCount ?? engine.summary.recoveredPendingFiles).formatted())
            }

            if let review, !review.groups.isEmpty {
                Section {
                    ForEach(review.groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(group.count.formatted()) × \(group.reason)")
                                .font(.caption.monospaced())
                            if !group.sampleIndices.isEmpty {
                                Text("Sample pages: \(group.sampleIndices.map(String.init).joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Why unverified pages failed (\(review.sampledUnverified) of \(review.unverifiedCount) sampled)")
                } footer: {
                    Text("Structure only (protobuf field numbers and wire types). No audio bytes or transcripts.")
                }
            } else if review == nil {
                Section {
                    HStack {
                        ProgressView()
                        Text("Inspecting review files…")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if engine.clearingReviewEvidence {
                    HStack {
                        ProgressView()
                        Text("Clearing review files…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("Clear review files", role: .destructive) { confirmingClear = true }
                        .disabled(!engine.canClearReviewEvidence)
                        .confirmationDialog("Clear review files from this iPhone?", isPresented: $confirmingClear) {
                            Button("Clear review files", role: .destructive) {
                                engine.clearReviewEvidence()
                            }
                        } message: {
                            Text("Removes files from unverified, conflicts, and quarantine on this iPhone. Your verified archived recordings are untouched, and cloud offload will no longer be blocked by these review files.")
                        }
                }
                if let message = engine.reviewEvidenceMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Archive exports already include these files under evidence/. Copy a diagnostic report from Archive › Diagnostics if you want to share the structural breakdown above.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Needs review")
        .task(id: engine.storageRevision) {
            review = await engine.inspectReviewEvidence()
        }
    }
}
