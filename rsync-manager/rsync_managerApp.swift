import AppKit
import SwiftUI

@main
struct rsync_managerApp: App {
    @StateObject private var viewModel: SyncTaskViewModel
    @StateObject private var updateChecker: UpdateChecker

    init() {
        #if DEBUG
        let testDirectory = ProcessInfo.processInfo.arguments.contains("-ui-testing")
            ? ProcessInfo.processInfo.environment["RSYNC_TEST_DIRECTORY"].map { URL(fileURLWithPath: $0) } : nil
        _viewModel = StateObject(wrappedValue: SyncTaskViewModel(storageDirectory: testDirectory))
        #else
        _viewModel = StateObject(wrappedValue: SyncTaskViewModel())
        #endif
        _updateChecker = StateObject(wrappedValue: UpdateChecker.makeAppChecker())
    }

    private var testAppearance: ColorScheme? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-ui-testing") else { return nil }
        return ProcessInfo.processInfo.arguments.contains("-dark") ? .dark : .light
        #else
        return nil
        #endif
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
                .environmentObject(updateChecker)
                .preferredColorScheme(testAppearance)
                .task { updateChecker.start() }
        }
        .defaultSize(width: 1080, height: 740)
        .commands {
            ProfileCommands()
            UpdateHelpCommands(updateChecker: updateChecker)
        }
        Settings {
            SettingsView()
                .environmentObject(updateChecker)
                .preferredColorScheme(testAppearance)
        }
    }
}

struct UpdateHelpCommands: Commands {
    @ObservedObject var updateChecker: UpdateChecker

    var body: some Commands {
        CommandGroup(after: .help) {
            if let version = updateChecker.availableVersion {
                Button("Update Available (\(version.description))…") {
                    updateChecker.openDownloadPage()
                }
            } else {
                Button(updateChecker.status == .checking ? "Checking for Updates…" : "Check for Updates…") {
                    updateChecker.triggerManualCheck(presentAlert: true)
                }
                .disabled(updateChecker.status == .checking)
            }
        }
    }
}

struct ProfileCommands: Commands {
    @FocusedValue(\.newSyncProfile) private var newProfile
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Sync Profile…") { newProfile?() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(newProfile == nil)
        }
    }
}

func promptFullDiskAccess() {
    let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    NSWorkspace.shared.open(url)
}
