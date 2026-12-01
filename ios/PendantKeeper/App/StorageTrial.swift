import Foundation
import Observation
import UIKit

private struct TrialEvent: Codable {
    let time: Date
    let event: String
    let runID: UUID?
    let protectedDataAvailable: Bool
    let systemProtectedDataAvailable: Bool?
    let closedPageRead: ClosedPageRead?
    let archiveState: String
    let committedPages: UInt32
    let detail: String?
}

private struct TrialReport: Codable {
    let schemaVersion: Int
    let profile: StorageProfile
    let osVersion: String
    let backgroundModes: [String]
    let snapshot: TrialSnapshot
    let events: [TrialEvent]
}

@MainActor
@Observable
final class StorageTrial {
    private(set) var snapshot = TrialSnapshot(committedPages: 0, observedFileProtections: [])
    private(set) var status = "Opening archive"
    private(set) var message: String?
    private(set) var canCapture = false
    private(set) var protectedDataAvailable = true
    private var profile: StorageProfile?
    private var storage: SyntheticArchive?
    private var events: [TrialEvent] = []
    private var eventLog: URL?
    private var task: Task<Void, Never>?
    private var runID: UUID?
    private var assertion = UIBackgroundTaskIdentifier.invalid
    private let files = FileManager.default

    var running: Bool { runID != nil }

    var canExport: Bool {
        !running && protectedDataAvailable && snapshot.committedPages > 0 && storage?.archive.state == .ready
    }

    func open(_ profile: StorageProfile) {
        stop()
        storage?.archive.close()
        storage = nil
        eventLog = nil
        events = []
        canCapture = false
        snapshot = TrialSnapshot(committedPages: 0, observedFileProtections: [])
        self.profile = profile
        message = nil
        protectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
        do {
            let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
            let directory = support.resolvingSymlinksInPath().appendingPathComponent("M1/\(profile.rawValue)")
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let log = directory.appendingPathComponent("events.json")
            if files.fileExists(atPath: log.path) {
                events = try JSONDecoder().decode([TrialEvent].self, from: Data(contentsOf: log))
            }
            eventLog = log
            storage = try SyntheticArchive(root: directory.appendingPathComponent("archive"), profile: profile,
                                           protectedDataAvailable: protectedDataAvailable)
            try refresh()
            try record("opened")
        } catch { fail(error) }
    }

    func availabilityChanged(_ available: Bool) {
        guard protectedDataAvailable != available, let storage else { return }
        protectedDataAvailable = available
        do {
            try storage.archive.setProtectedDataAvailable(available)
            let detail = snapshot.committedPages == 0 ? nil :
                storage.boundaryStatus(through: snapshot.committedPages - 1)
            if available { try refresh() }
            else { status = String(describing: storage.archive.state) }
            try record(available ? "protected-data-available" : "protected-data-unavailable",
                       detail: detail, closedPageRead: storage.readClosedPage())
        } catch { fail(error) }
    }

    func start() {
        guard !running, protectedDataAvailable, canCapture, let storage else { return }
        message = nil
        let id = UUID()
        runID = id
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "M1 synthetic capture") { [weak self] in
            guard let self, runID == id else { return }
            stop(reason: "background-time-expired")
        }
        guard runID == id else {
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
            return
        }
        assertion = backgroundTask
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try record("started", detail: assertion == .invalid ? "No background assertion granted" : nil)
                for _ in 0..<80 {
                    try Task.checkCancellation()
                    let index = snapshot.committedPages
                    if index == SyntheticArchive.pageLimit { break }
                    try storage.append(index)
                    if index == 0, protectedDataAvailable {
                        // Resolve an already closed page while its key is still available.
                        snapshot = try storage.inspect()
                    } else {
                        snapshot = TrialSnapshot(committedPages: index + 1, observedFileProtections: snapshot.observedFileProtections)
                    }
                    status = String(describing: storage.archive.state)
                    try record("committed", detail: "Page \(index)",
                               closedPageRead: protectedDataAvailable ? nil : storage.readClosedPage())
                    try await Task.sleep(for: .milliseconds(500))
                }
                stop(reason: "completed")
            } catch is CancellationError {
                // The caller stopped the run and released the background assertion.
            } catch { fail(error) }
        }
    }

    func stop(reason: String = "stopped") {
        guard running else { return }
        task?.cancel()
        task = nil
        let ending = assertion
        assertion = .invalid
        defer {
            runID = nil
            if ending != .invalid { UIApplication.shared.endBackgroundTask(ending) }
        }
        do {
            if reason != "background-time-expired", protectedDataAvailable,
               UIApplication.shared.applicationState == .active { try refresh() }
            try record(reason)
        } catch {
            canCapture = false
            message = error.localizedDescription
        }
    }

    func export() {
        guard canExport, let profile, let storage else { return }
        do {
            try refresh()
            let documents = try files.url(for: .documentDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
            let name = "M1-\(profile.rawValue)-\(UUID().uuidString)"
            let destination = documents.appendingPathComponent(name, isDirectory: true)
            let report = TrialReport(schemaVersion: 2, profile: profile, osVersion: UIDevice.current.systemVersion,
                                     backgroundModes: Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? [],
                                     snapshot: snapshot, events: events)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try storage.export(to: destination, report: encoder.encode(report))
            message = "Exported \(name) for USB file sharing."
        } catch { message = error.localizedDescription }
    }

    private func refresh() throws {
        guard let storage else { return }
        status = String(describing: storage.archive.state)
        canCapture = false
        if storage.archive.state == .ready, protectedDataAvailable {
            snapshot = try storage.inspect()
            canCapture = snapshot.committedPages < SyntheticArchive.pageLimit
        }
    }

    private func record(_ event: String, detail: String? = nil, closedPageRead: ClosedPageRead? = nil) throws {
        guard let eventLog else { return }
        events.append(TrialEvent(time: Date(), event: event, runID: runID, protectedDataAvailable: protectedDataAvailable,
                                 systemProtectedDataAvailable: UIApplication.shared.isProtectedDataAvailable, closedPageRead: closedPageRead,
                                 archiveState: status, committedPages: snapshot.committedPages, detail: detail))
        try JSONEncoder().encode(events).write(to: eventLog, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func fail(_ error: Error) {
        stop(reason: "failed")
        canCapture = false
        if let storage { status = String(describing: storage.archive.state) }
        message = error.localizedDescription
    }
}
