import SwiftUI
import UIKit

/// Archive → About: which build is on this iPhone, so the owner can match it to a GitHub Actions run.
struct AboutView: View {
    private let info = KeeperBuildInfo.current

    var body: some View {
        List {
            Section {
                LabeledContent("App", value: info.appName)
                LabeledContent("Version", value: info.versionLabel)
                LabeledContent("Build", value: info.buildLabel)
                LabeledContent("Commit", value: info.commitLabel)
                if let built = info.builtLabel() {
                    LabeledContent("Built", value: built)
                }
            } footer: {
                Text("For Keeper S, Build is the GitHub Actions run number. Builds from Xcode show Local build.")
            }
            Section {
                HStack {
                    Text(info.summaryLine)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy") { UIPasteboard.general.string = info.summaryLine }
                        .buttonStyle(.borderless)
                }
            } header: {
                Text("For bug reports")
            } footer: {
                Text("Touch and hold the line, or tap Copy, to paste it into a bug report.")
            }
        }
        .navigationTitle("About")
    }
}
