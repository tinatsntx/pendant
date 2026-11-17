import Foundation
import Observation
import UIKit

private struct TrialEvent: Codable {
    let time: Date
    let event: String
    let protectedDataAvailable: Bool
    let archiveState: String
    let committedPages: UInt32
    let detail: String?
}

private struct TrialReport: Codable {
    let profile: StorageProfile
    let osVersion: String
    let backgroundModes: [String]
    let snapshot: TrialSnapshot
    let events: [TrialEvent]
}

@MainActor
@Observable
final class StorageTrial {
    private(set) var running = false
    private(set) var snapshot = TrialSnapshot(committedPages: 0, observedFileProtection: nil)
    private(set) var status = "Opening archive"
    private(set) var message: String?
    private(set) var canCapture = false
    private(set) var protectedDataAvailable = true
    private var profile: StorageProfile?
    private var storage: SyntheticArchive?
    private var events: [TrialEvent] = []
    private var eventLog: URL?
    private var task: Task<Void, Never>?
    private var assertion = UIBackgroundTaskIdentifier.invalid
    private let files = FileManager.default

    func open(_ profile: StorageProfile) {
        stop()
        storage?.archive.close()
        storage = nil
        eventLog = nil
        events = []
        canCapture = false
        snapshot = TrialSnapshot(committedPages: 0, observedFileProtection: nil)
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
            if available { try refresh() }
            else { status = String(describing: storage.archive.state) }
            let detail = snapshot.committedPages == 0 ? nil :
                storage.boundaryStatus(through: snapshot.committedPages - 1)
            try record(available ? "protected-data-available" : "protected-data-unavailable", detail: detail)
        } catch { fail(error) }
    }

    func start() {
        guard !running, protectedDataAvailable, canCapture, let storage else { return }
        message = nil
        running = true
        assertion = UIApplication.shared.beginBackgroundTask(withName: "M1 synthetic capture") { [weak self] in
            self?.stop(reason: "background-time-expired")
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try record("started", detail: assertion == .invalid ? "No background assertion granted" : nil)
                for _ in 0..<80 {
                    try Task.checkCancellation()
                    let index = snapshot.committedPages
                    try storage.append(index)
                    snapshot = TrialSnapshot(committedPages: index + 1, observedFileProtection: snapshot.observedFileProtection)
                    status = String(describing: storage.archive.state)
                    try record("committed", detail: "Page \(index)")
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
        running = false
        task?.cancel()
        task = nil
        if assertion != .invalid {
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }
        do {
            if protectedDataAvailable { try refresh() }
            try record(reason)
        } catch {
            canCapture = false
            message = error.localizedDescription
        }
    }

    func export() {
        guard !running, protectedDataAvailable, let profile, let storage else { return }
        do {
            guard storage.archive.state == .ready else { throw TrialError.archiveUnavailable }
            try refresh()
            let documents = try files.url(for: .documentDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
            let name = "M1-\(profile.rawValue)-\(UUID().uuidString)"
            let destination = documents.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: destination, withIntermediateDirectories: false)
            try storage.copyRawPages(to: destination)
            let report = TrialReport(profile: profile, osVersion: UIDevice.current.systemVersion,
                                     backgroundModes: Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? [],
                                     snapshot: snapshot, events: events)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(report).write(to: destination.appendingPathComponent("report.json"), options: .atomic)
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

    private func record(_ event: String, detail: String? = nil) throws {
        guard let eventLog else { return }
        events.append(TrialEvent(time: Date(), event: event, protectedDataAvailable: protectedDataAvailable,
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
