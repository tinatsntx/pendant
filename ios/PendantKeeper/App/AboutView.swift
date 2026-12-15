import SwiftUI
import UIKit

/// Archive → About: which build is on this iPhone, so the owner can match it to a GitHub Actions run.
struct AboutView: View {
    private let info = KeeperBuildInfo.current

    var body: some View {
        List {
            Section {
                Image("KeeperLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 270)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                LabeledContent("App", value: info.appName)
                LabeledContent("Version", value: info.versionLabel)
                LabeledContent("Build", value: info.buildLabel)
                LabeledContent("Commit", value: info.commitLabel)
                if let built = info.builtLabel() {
                    LabeledContent("Built", value: built)
                }
            } footer: {
                Text("For a build from GitHub Actions, Build is the run number. A build made on the Mac shows Local build.")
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
