import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var viewModel: SyncTaskViewModel
    @State private var copiedInstallCommand = false

    private var engineManager: RsyncEngineManager { viewModel.engineManager }

    private var preferenceBinding: Binding<RsyncEnginePreference> {
        Binding(
            get: { engineManager.preference },
            set: { engineManager.preference = $0 }
        )
    }

    var body: some View {
        Form {
            Section("Sync Engine") {
                Picker("Rsync engine", selection: preferenceBinding) {
                    Text(RsyncEnginePreference.automatic.title).tag(RsyncEnginePreference.automatic)
                    Text(engineManager.isHomebrewInstalled
                         ? RsyncEnginePreference.homebrew.title
                         : "\(RsyncEnginePreference.homebrew.title) (Not installed)")
                        .tag(RsyncEnginePreference.homebrew)
                    Text(RsyncEnginePreference.system.title).tag(RsyncEnginePreference.system)
                }
                .accessibilityIdentifier("rsyncEnginePicker")

                Text("Automatic uses Homebrew GNU rsync when installed and falls back to /usr/bin/rsync.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Active executable") {
                    Text(engineManager.activeEngine.path)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("Version", value: engineManager.activeEngine.versionSummary)

                HStack {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        engineManager.refresh()
                    }
                    Spacer()
                }

                if !engineManager.isHomebrewInstalled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Install GNU rsync 3.x with Homebrew for incremental recursion and live overall scan/transfer progress:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Text("brew install rsync")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                            Button(copiedInstallCommand ? "Copied" : "Copy Command") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("brew install rsync", forType: .string)
                                copiedInstallCommand = true
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            Section("Help") {
                RsyncGuideLink()
                Button("Open Full Disk Access Settings", systemImage: "lock.shield") { promptFullDiskAccess() }
                Text("If rsync cannot access a protected folder, review the app’s permissions in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 460)
        .onAppear {
            engineManager.refresh()
            copiedInstallCommand = false
        }
    }
}
