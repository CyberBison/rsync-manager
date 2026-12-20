import Foundation

@MainActor
final class SSHControlMaster {
    let socketPath: String
    let target: String
    let baseSSHArgs: [String]
    private var isClosed = false

    private init(socketPath: String, target: String, baseSSHArgs: [String]) {
        self.socketPath = socketPath
        self.target = target
        self.baseSSHArgs = baseSSHArgs
    }

    static func legacySSHTarget(from spec: String) -> String? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.lowercased().hasPrefix("rsync://"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.hasPrefix("."),
              !trimmed.contains("::"),
              let colonIndex = trimmed.firstIndex(of: ":") else {
            return nil
        }
        let userHost = String(trimmed[..<colonIndex])
        guard !userHost.isEmpty, !userHost.contains("/") else { return nil }
        return userHost
    }

    static func start(
        target: String,
        baseSSHArgs: [String],
        environment: [String: String] = [:],
        askPassCleanup: (@Sendable () -> Void)? = nil
    ) async -> SSHControlMaster? {
        let socketPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("rsm-\(UUID().uuidString.prefix(8)).sock").path
        guard socketPath.utf8.count < 100 else {
            askPassCleanup?()
            return nil
        }

        var parts = [
            "/usr/bin/ssh",
            "-M", "-f", "-N",
            "-o ControlPersist=no",
            "-o ExitOnForwardFailure=yes",
            "-S \(ShellHelper.quote(socketPath))"
        ]
        parts.append(contentsOf: baseSSHArgs)
        parts.append(ShellHelper.quote(target))
        let command = parts.joined(separator: " ")

        let exitCode: Int32 = await withCheckedContinuation { continuation in
            do {
                _ = try ShellHelper.startCommand(
                    command,
                    environment: environment,
                    cleanup: askPassCleanup
                ) { _, code in
                    continuation.resume(returning: code)
                }
            } catch {
                continuation.resume(returning: -1)
            }
        }

        if exitCode == 0 && FileManager.default.fileExists(atPath: socketPath) {
            return SSHControlMaster(socketPath: socketPath, target: target, baseSSHArgs: baseSSHArgs)
        }
        try? FileManager.default.removeItem(atPath: socketPath)
        return nil
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        let socket = socketPath
        let target = self.target
        var parts = ["/usr/bin/ssh", "-O", "exit", "-S \(ShellHelper.quote(socket))"]
        parts.append(contentsOf: baseSSHArgs)
        parts.append(ShellHelper.quote(target))
        let command = parts.joined(separator: " ")
        _ = try? ShellHelper.startCommand(command) { _, _ in
            try? FileManager.default.removeItem(atPath: socket)
        }
    }
}
