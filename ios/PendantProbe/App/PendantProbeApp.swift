import Foundation
import SwiftUI

@main
struct PendantProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

private struct ProbeView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = ProbeSession(makeRadio: { ProbeBluetooth() })
    @State private var exportMessage: String?
    @State private var legacyBackupError: String?

    var body: some View {
        @Bindable var session = session
        NavigationStack {
            Form {
                Section("Before starting") {
                    Toggle("Both archive copies and the final Limitless sync are verified",
                           isOn: $session.archiveAndSyncVerified)
                    Toggle("I approve this one probe", isOn: $session.approved)
                    Text("Use the iPhone already paired with the Pendant. If iOS asks to pair, cancel the prompt and stop the probe.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .disabled(session.isActive)

                Section("Probe") {
                    Text(status)
                    if let legacyBackupError { Text(legacyBackupError) }
                    if session.isActive {
                        Button("Stop probe") { session.stop() }
                            .disabled(session.phase == .disconnecting)
                    } else {
                        Button("Find Pendant") {
                            exportMessage = nil
                            session.start()
                        }
                        .disabled(!session.canStart)
                    }
                    if session.phase == .choosing || session.phase == .scanning {
                        ForEach(session.candidates) { candidate in
                            Button {
                                session.choose(candidate.id)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(candidate.name ?? "Unnamed Pendant")
                                    Text(candidate.route == .alreadyConnected ? "Already connected to iPhone" : "Seen in scan")
                                        .font(.footnote)
                                    Text(String(candidate.id.uuidString.suffix(8))).font(.caption.monospaced())
                                }
                            }
                        }
                    }
                }

                if let report = session.report {
                    Section("Result") {
                        Text(report.outcome.rawValue.capitalized)
                        if let result = report.metadata {
                            LabeledContent("Battery", value: result.batteryPercent.map { "\($0)%" } ?? "Unavailable")
                            LabeledContent("Firmware", value: result.firmwareRevision ?? "Unavailable")
                            LabeledContent("Services", value: result.services.joined(separator: ", "))
                            ForEach(Array(result.notes.enumerated()), id: \.offset) { _, note in
                                Text(note)
                            }
                        }
                        if let reason = report.reason { Text(reason) }
                        Button("Save USB report") { save(report) }
                        if let exportMessage { Text(exportMessage) }
                    }
                }
            }
            .navigationTitle("Pendant Probe")
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { excludeLegacyReports() }
            if phase == .background && session.phase != .disconnecting { session.stop() }
        }
    }

    private var status: String {
        switch session.phase {
        case .idle: "Ready"
        case .starting: "Checking Bluetooth availability"
        case .scanning: "Scanning for up to 30 seconds"
        case .choosing: "Select your Pendant to read its metadata"
        case .reading: "Reading the selected Pendant"
        case .disconnecting: "Disconnecting"
        case .finished: "Probe ended"
        }
    }

    private func save(_ report: ProbeReport) {
        do {
            let destination = try report.saveUSBReport(in: .documentsDirectory)
            exportMessage = "Saved \(destination.lastPathComponent) in Probe Reports for USB file sharing."
        } catch {
            exportMessage = error.localizedDescription
        }
    }

    private func excludeLegacyReports() {
        do {
            try ProbeReport.excludeLegacyUSBReports(in: .documentsDirectory)
            legacyBackupError = nil
        } catch {
            legacyBackupError = "Could not exclude all older USB reports from backup. \(error.localizedDescription)"
        }
    }
}
