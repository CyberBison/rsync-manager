import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var updateChecker: UpdateChecker

    var body: some View {
        Form {
            Section("Rsync Manager") {
                LabeledContent("Sync engine", value: "/usr/bin/rsync")
                Text("Configure folders, behaviour, and exclusions in each profile. Appearance follows your Mac’s settings.")
                    .foregroundStyle(.secondary)
            }
            Section("Updates") {
                LabeledContent("Version", value: updateChecker.currentVersionString)
                if let version = updateChecker.availableVersion {
                    Button {
                        updateChecker.openDownloadPage()
                    } label: {
                        Label("Update Available (\(version.description))", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.green)
                } else {
                    HStack(spacing: 10) {
                        Button("Check for Updates…") {
                            updateChecker.triggerManualCheck(presentAlert: false)
                        }
                        .disabled(updateChecker.status == .checking)
                        switch updateChecker.status {
                        case .checking:
                            ProgressView().controlSize(.small)
                            Text("Checking…").font(.callout).foregroundStyle(.secondary)
                        case .upToDate:
                            Text("Up to date").font(.callout).foregroundStyle(.secondary)
                        case .failed(let message):
                            Text(message).font(.callout).foregroundStyle(.secondary)
                        case .idle, .updateAvailable:
                            EmptyView()
                        }
                    }
                }
                Text("Checks for new releases online and links to rsync.cyberbison.dev. Works with or without Homebrew.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Help") {
                RsyncGuideLink()
                Button("Open Full Disk Access Settings", systemImage: "lock.shield") { promptFullDiskAccess() }
                Text("If rsync cannot access a protected folder, review the app’s permissions in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).frame(width: 480, height: 540)
    }
}
