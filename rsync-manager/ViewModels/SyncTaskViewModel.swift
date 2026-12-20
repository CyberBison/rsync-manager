//
//  SyncTaskViewModel.swift
//  rsync-manager
//
//  Created by CyberBison on 23.01.2025.
//

import Combine
import Foundation

@MainActor
class SyncTaskViewModel: ObservableObject {
    @Published var tasks: [SyncTask] = []
    @Published var selectedTask: SyncTask?
    @Published var logs: [LogEntry] = []
    
    @Published private(set) var runningTaskID: UUID?
    @Published private(set) var runStartedAt: Date?
    @Published private(set) var isStopping = false
    @Published private(set) var syncProgress: Double?
    @Published private(set) var currentTransferFile: String?
    @Published private(set) var syncPhaseDescription: String?
    @Published private(set) var activeWorkerCount: Int = 0

    let engineManager: RsyncEngineManager
    var activeRsyncEngine: RsyncEngineInfo { engineManager.activeEngine }

    var syncProgressPercentage: Int? {
        syncProgress.map { Int(($0 * 100).rounded()) }
    }

    private var runningProcesses: [UUID: Process] = [:]
    private var activeControlMaster: SSHControlMaster?
    private var engineCancellable: AnyCancellable?

    private let tasksFileName = "sync_tasks.json"
    private let logsFileName = "sync_logs.json"
    
    private let storageDirectory: URL?

    init(storageDirectory: URL? = nil, engineManager: RsyncEngineManager? = nil) {
        self.storageDirectory = storageDirectory
        self.engineManager = engineManager ?? RsyncEngineManager()
        self.engineCancellable = self.engineManager.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        loadTasks()
        loadLogs()
    }
    
    func addTask(name: String, arguments: String, source: String, destination: String, parallelTransfers: Int = 1) {
        let newTask = SyncTask(
            id: UUID(),
            name: name,
            arguments: arguments,
            source: source,
            destination: destination,
            lastSyncDate: nil,
            lastSyncStatus: nil,
            isActive: true,
            parallelTransfers: parallelTransfers
        )
        tasks.append(newTask)
    }
    
    func updateTask(_ task: SyncTask, name: String, arguments: String, source: String, destination: String, parallelTransfers: Int = 1) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            let updated = SyncTask(
                id: task.id,
                name: name,
                arguments: arguments,
                source: source,
                destination: destination,
                lastSyncDate: task.lastSyncDate,
                lastSyncStatus: task.lastSyncStatus,
                isActive: task.isActive,
                parallelTransfers: parallelTransfers
            )
            tasks[index] = updated
            if selectedTask?.id == task.id {
                selectedTask = updated
            }
        }
    }

    static func isLocalPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasPrefix("rsync://") {
            return false
        }
        if trimmed.hasPrefix("/") || trimmed == "~" || trimmed.hasPrefix("~/") {
            return true
        }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            if let slashIndex = trimmed.firstIndex(of: "/") {
                if colonIndex < slashIndex {
                    return false
                }
            } else {
                return false
            }
        }
        return true
    }

    static func isDryRun(_ arguments: String) -> Bool {
        arguments.split(whereSeparator: { $0.isWhitespace }).contains { token in
            if token == "--dry-run" { return true }
            guard token.hasPrefix("-"), !token.hasPrefix("--"), !token.contains("=") else { return false }
            let flags = token.dropFirst()
            return !flags.isEmpty && flags.allSatisfy(\.isLetter) && !flags.contains(where: { "efTMB".contains($0) }) && flags.contains("n")
        }
    }

    /// GNU rsync 3.x walks absolute destination paths component-by-component with openat(O_RDONLY),
    /// which fails with EPERM under macOS App Sandbox when only the destination folder (not its parents)
    /// is granted via a security-scoped bookmark. Setting the process cwd via posix_spawn chdir and
    /// passing "." bypasses the parent walk while keeping the exec prefix intact.
    func resolveGNU3LocalDestination(
        source: String,
        destination: String,
        arguments: String
    ) -> (destination: String, currentDirectoryURL: URL?) {
        guard activeRsyncEngine.isGNU3 else { return (destination, nil) }
        guard Self.isLocalPath(destination) else { return (destination, nil) }
        if Self.isLocalPath(source) && !source.hasPrefix("/") {
            return (destination, nil)
        }
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "./" else { return (destination, nil) }

        var normalized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }

        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: normalized, isDirectory: &isDir) {
            guard isDir.boolValue else { return (destination, nil) }
            return (".", URL(fileURLWithPath: normalized, isDirectory: true))
        }

        if !Self.isDryRun(arguments),
           (try? fileManager.createDirectory(atPath: normalized, withIntermediateDirectories: true)) != nil {
            return (".", URL(fileURLWithPath: normalized, isDirectory: true))
        }
        return (destination, nil)
    }

    func buildRsyncCommand(
        for task: SyncTask,
        arguments overrideArguments: String? = nil,
        source overrideSource: String? = nil,
        destination overrideDestination: String? = nil,
        controlSocketPath: String? = nil
    ) -> String {
        let enginePath = activeRsyncEngine.path
        let executable = enginePath.contains(" ") ? ShellHelper.quote(enginePath) : enginePath
        let effectiveArgs = overrideArguments ?? task.arguments
        let sourceArg = overrideSource ?? task.source
        let destArg = overrideDestination ?? task.destination

        var extraArgs = ""
        let tokens = effectiveArgs.split(whereSeparator: \.isWhitespace)
        let hasCustomRsh = tokens.contains("-e") || tokens.contains { $0.hasPrefix("--rsh") }
        if let controlSocketPath, !hasCustomRsh {
            let sshCmd = "/usr/bin/ssh -o ControlPath=\(ShellHelper.quote(controlSocketPath)) -o ControlMaster=no"
            extraArgs = " -e \(ShellHelper.quote(sshCmd))"
        }
        let argsPart = effectiveArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = argsPart.isEmpty ? "exec \(executable)" : "exec \(executable) \(argsPart)"
        return "\(prefix)\(extraArgs) \(ShellHelper.quote(sourceArg)) \(ShellHelper.quote(destArg))"
    }
    
    func runSync(task: SyncTask) {
        guard runningTaskID == nil else { return }
        runningTaskID = task.id
        runStartedAt = Date()
        isStopping = false
        syncProgress = nil
        currentTransferFile = nil
        syncPhaseDescription = "Connecting & scanning files…"
        activeWorkerCount = 0

        if task.parallelTransfers > 1 && ParallelSyncPlanner.canUseParallelTransfers(arguments: task.arguments) {
            Task { [weak self] in
                await self?.runParallelSync(task: task)
            }
            return
        }

        runSingleStreamSync(task: task)
    }

    private func runSingleStreamSync(task: SyncTask, controlSocketPath: String? = nil, prefixNotes: [String] = []) {
        let engine = activeRsyncEngine
        let effectiveArgs = RsyncProgressParser.decorateArguments(task.arguments, engine: engine, forParallelWorker: false)
        let (effectiveDestination, currentDirectoryURL) = resolveGNU3LocalDestination(
            source: task.source,
            destination: task.destination,
            arguments: effectiveArgs
        )
        let baseCommand = buildRsyncCommand(
            for: task,
            arguments: effectiveArgs,
            destination: effectiveDestination,
            controlSocketPath: controlSocketPath
        )
        let mode: RsyncProgressMode = engine.supportsInfoProgress2 ? .gnuProgress2 : .openrsync
        var parser = RsyncProgressParser(mode: mode)
        let processKey = UUID()

        do {
            let process = try ShellHelper.startCommand(
                baseCommand,
                currentDirectoryURL: currentDirectoryURL,
                onOutput: { [weak self] chunk in
                    guard let self else { return }
                    parser.ingest(chunk)
                    if let progress = parser.progress {
                        if self.syncProgress != progress { self.syncProgress = progress }
                        if self.syncPhaseDescription != nil {
                            self.syncPhaseDescription = nil
                        }
                    } else if let scanned = parser.scannedFileCount {
                        self.syncPhaseDescription = RsyncProgressParser.scanningPhaseText(scannedFiles: scanned)
                    }
                    if let file = parser.currentTransferFile, self.currentTransferFile != file {
                        self.currentTransferFile = file
                    }
                }
            ) { [weak self] _, exitCode in
                guard let self else { return }
                self.runningProcesses.removeValue(forKey: processKey)
                parser.finish()
                let output = Self.combineSections(prefixNotes + [parser.formattedOutput])
                self.finishRun(taskId: task.id, output: output, exitCode: exitCode)
            }
            runningProcesses[processKey] = process
        } catch {
            finishRun(taskId: task.id, output: Self.combineSections(prefixNotes + [error.localizedDescription]), exitCode: 1)
        }
    }

    private func runParallelSync(task: SyncTask) async {
        let engine = activeRsyncEngine
        var notes: [String] = []

        // Attempt optional SSH ControlMaster when legacy SSH endpoint is used without custom -e.
        let tokens = task.arguments.split(whereSeparator: \.isWhitespace)
        let hasCustomRsh = tokens.contains("-e") || tokens.contains { $0.hasPrefix("--rsh") }
        let sshTarget = hasCustomRsh ? nil : (SSHControlMaster.legacySSHTarget(from: task.source) ?? SSHControlMaster.legacySSHTarget(from: task.destination))
        if let sshTarget {
            syncPhaseDescription = "Opening shared SSH connection…"
            activeControlMaster = await SSHControlMaster.start(
                target: sshTarget,
                baseSSHArgs: ["-o StrictHostKeyChecking=accept-new", "-o BatchMode=yes"]
            )
            if isStopping {
                finishRun(taskId: task.id, output: "Sync cancelled by user.", exitCode: 1)
                return
            }
        }
        let socketPath = activeControlMaster?.socketPath

        // Phase 1: Discovery dry-run
        syncPhaseDescription = "Scanning files…"
        let discoveryArgs = ParallelSyncPlanner.discoveryArguments(from: task.arguments)
        let (discoveryDestination, discoveryCwd) = resolveGNU3LocalDestination(
            source: task.source,
            destination: task.destination,
            arguments: discoveryArgs
        )
        let discoveryCommand = buildRsyncCommand(
            for: task,
            arguments: discoveryArgs,
            destination: discoveryDestination,
            controlSocketPath: socketPath
        )
        let discoveryResult = await runTrackedCommand(discoveryCommand, currentDirectoryURL: discoveryCwd) { [weak self] _ in
            guard let self else { return }
            if self.syncPhaseDescription == nil {
                self.syncPhaseDescription = "Scanning files…"
            }
        }

        if isStopping || discoveryResult.exitCode != 0 {
            let output = Self.combineSections(notes + [discoveryResult.output])
            finishRun(taskId: task.id, output: output, exitCode: discoveryResult.exitCode)
            return
        }

        let plan = ParallelSyncPlanner.parseDiscoveryOutput(
            discoveryResult.output,
            source: task.source,
            destination: task.destination,
            arguments: task.arguments
        )

        if plan.transferFiles.isEmpty && plan.directoriesToCreate.isEmpty && !plan.needsFinalizationPass {
            let output = Self.combineSections(notes + ["Already up to date."])
            finishRun(taskId: task.id, output: output, exitCode: 0)
            return
        }

        if plan.transferFiles.count <= 1 {
            runSingleStreamSync(task: task, controlSocketPath: socketPath, prefixNotes: notes)
            return
        }

        var logSections = notes

        // Pre-create new directories before parallel workers run.
        if !plan.directoriesToCreate.isEmpty {
            syncPhaseDescription = "Creating \(plan.directoriesToCreate.count) directories…"
            let dirsInput = ParallelSyncPlanner.filesFromInputData(plan.directoriesToCreate)
            let dirsArgs = "\(ParallelSyncPlanner.workerArguments(from: task.arguments)) --files-from=- -0 --dirs --no-recursive"
            let (dirsDestination, dirsCwd) = resolveGNU3LocalDestination(
                source: plan.workerSource,
                destination: plan.workerDestination,
                arguments: dirsArgs
            )
            let dirsCommand = buildRsyncCommand(
                for: task,
                arguments: dirsArgs,
                source: plan.workerSource,
                destination: dirsDestination,
                controlSocketPath: socketPath
            )
            let dirsResult = await runTrackedCommand(dirsCommand, currentDirectoryURL: dirsCwd, standardInputData: dirsInput)
            if isStopping || dirsResult.exitCode != 0 {
                logSections.append(dirsResult.output)
                finishRun(taskId: task.id, output: Self.combineSections(logSections), exitCode: dirsResult.exitCode)
                return
            }
        }

        // Phase 2: LPT size-balanced parallel workers
        let buckets = ParallelSyncPlanner.partitionFiles(plan.transferFiles, workerCount: task.parallelTransfers)
        let totalFiles = plan.transferFiles.count
        let totalBytes = plan.transferFiles.reduce(Int64(0)) { $0 + $1.size }
        let baseWorkerArgs = RsyncProgressParser.decorateArguments(
            ParallelSyncPlanner.workerArguments(from: task.arguments),
            engine: engine,
            forParallelWorker: true
        )

        activeWorkerCount = buckets.count
        syncProgress = nil
        currentTransferFile = nil
        syncPhaseDescription = "Scanning files…"

        let workerRun = await runWorkersConcurrently(
            task: task,
            buckets: buckets,
            baseWorkerArgs: baseWorkerArgs,
            workerSource: plan.workerSource,
            workerDestination: plan.workerDestination,
            controlSocketPath: socketPath,
            totalFiles: totalFiles,
            totalBytes: totalBytes
        )
        activeWorkerCount = 0

        if let failure = workerRun.results.first(where: { $0.exitCode != 0 }) {
            let summary = RsyncProgressParser.formatCombinedSummary(
                summaries: workerRun.summaries,
                elapsedSeconds: Date().timeIntervalSince(workerRun.startedAt)
            )
            let combined = RsyncProgressParser.combineWorkerOutputs(
                banner: workerRun.banner,
                outputs: workerRun.results.map(\.output),
                summary: summary
            )
            if !combined.isEmpty {
                logSections.append(combined)
            }
            finishRun(taskId: task.id, output: Self.combineSections(logSections), exitCode: failure.exitCode)
            return
        }
        if isStopping {
            let summary = RsyncProgressParser.formatCombinedSummary(
                summaries: workerRun.summaries,
                elapsedSeconds: Date().timeIntervalSince(workerRun.startedAt)
            )
            let combined = RsyncProgressParser.combineWorkerOutputs(
                banner: workerRun.banner,
                outputs: workerRun.results.map(\.output),
                summary: summary
            )
            if !combined.isEmpty {
                logSections.append(combined)
            }
            finishRun(taskId: task.id, output: Self.combineSections(logSections), exitCode: 1)
            return
        }

        // Phase 3: Finalization sweep for metadata, symlinks, and --delete
        if plan.needsFinalizationPass {
            currentTransferFile = nil
            syncPhaseDescription = "Finalizing metadata & deletions…"
            let (sweepDestination, sweepCwd) = resolveGNU3LocalDestination(
                source: task.source,
                destination: task.destination,
                arguments: task.arguments
            )
            let sweepCommand = buildRsyncCommand(
                for: task,
                arguments: task.arguments,
                destination: sweepDestination,
                controlSocketPath: socketPath
            )
            let sweepResult = await runTrackedCommand(sweepCommand, currentDirectoryURL: sweepCwd)
            var sweepParser = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
            sweepParser.ingest(sweepResult.output)
            sweepParser.finish()
            let summary = RsyncProgressParser.formatCombinedSummary(
                summaries: workerRun.summaries,
                finalizationSummary: sweepParser.transferSummary,
                elapsedSeconds: Date().timeIntervalSince(workerRun.startedAt)
            )
            let combined = RsyncProgressParser.combineWorkerOutputs(
                banner: workerRun.banner ?? sweepParser.fileListBanner,
                outputs: workerRun.results.map(\.output) + [sweepParser.formattedOutput],
                summary: summary
            )
            if !combined.isEmpty {
                logSections.append(combined)
            }
            finishRun(taskId: task.id, output: Self.combineSections(logSections), exitCode: sweepResult.exitCode)
            return
        }

        let summary = RsyncProgressParser.formatCombinedSummary(
            summaries: workerRun.summaries,
            elapsedSeconds: Date().timeIntervalSince(workerRun.startedAt)
        )
        let combined = RsyncProgressParser.combineWorkerOutputs(
            banner: workerRun.banner,
            outputs: workerRun.results.map(\.output),
            summary: summary
        )
        if !combined.isEmpty {
            logSections.append(combined)
        }
        finishRun(taskId: task.id, output: Self.combineSections(logSections), exitCode: 0)
    }

    private func runWorkersConcurrently(
        task: SyncTask,
        buckets: [[ParallelTransferFile]],
        baseWorkerArgs: String,
        workerSource: String,
        workerDestination: String,
        controlSocketPath: String?,
        totalFiles: Int,
        totalBytes: Int64
    ) async -> (results: [(output: String, exitCode: Int32)], banner: String?, summaries: [RsyncProgressParser.TransferSummary], startedAt: Date) {
        var prepared: [(command: String, currentDirectoryURL: URL?, inputData: Data)] = []
        for bucket in buckets {
            let inputData = ParallelSyncPlanner.filesFromInputData(bucket.map(\.relativePath))
            let workerArgs = "\(baseWorkerArgs) --files-from=- -0"
            let (effectiveDestination, currentDirectoryURL) = resolveGNU3LocalDestination(
                source: workerSource,
                destination: workerDestination,
                arguments: workerArgs
            )
            let command = buildRsyncCommand(
                for: task,
                arguments: workerArgs,
                source: workerSource,
                destination: effectiveDestination,
                controlSocketPath: controlSocketPath
            )
            prepared.append((command, currentDirectoryURL, inputData))
        }

        let bucketCounts = buckets.map(\.count)
        var parsers = Array(repeating: RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true), count: prepared.count)
        var latestFile: String?
        var results = Array(repeating: (output: "", exitCode: Int32(0)), count: prepared.count)
        var remaining = prepared.count
        var activeCount = prepared.count
        var failed = false
        let workersStartedAt = Date()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            for idx in prepared.indices {
                let key = UUID()
                let entry = prepared[idx]
                do {
                    let process = try ShellHelper.startCommand(
                        entry.command,
                        currentDirectoryURL: entry.currentDirectoryURL,
                        standardInputData: entry.inputData,
                        onOutput: { [weak self] chunk in
                            guard let self else { return }
                            let previousFile = parsers[idx].currentTransferFile
                            parsers[idx].ingest(chunk)
                            if let file = parsers[idx].currentTransferFile, file != previousFile {
                                latestFile = file
                            }
                            let agg = RsyncProgressParser.aggregateParallelProgress(
                                parsers: parsers,
                                bucketCounts: bucketCounts
                            )
                            if let latestFile {
                                if let progress = agg.progress, self.syncProgress != progress {
                                    self.syncProgress = progress
                                }
                                if self.syncPhaseDescription != nil {
                                    self.syncPhaseDescription = nil
                                }
                                if self.currentTransferFile != latestFile {
                                    self.currentTransferFile = latestFile
                                }
                            } else {
                                if self.syncProgress != nil { self.syncProgress = nil }
                                let phase = RsyncProgressParser.scanningPhaseText(scannedFiles: agg.scannedFiles)
                                if self.syncPhaseDescription != phase {
                                    self.syncPhaseDescription = phase
                                }
                            }
                        }
                    ) { [weak self] _, exitCode in
                        guard let self else { return }
                        self.runningProcesses.removeValue(forKey: key)
                        parsers[idx].finish()
                        if exitCode == 0 {
                            parsers[idx].markWorkerFinished(fallbackTotal: bucketCounts[idx])
                            let agg = RsyncProgressParser.aggregateParallelProgress(
                                parsers: parsers,
                                bucketCounts: bucketCounts
                            )
                            if self.syncProgress != agg.progress { self.syncProgress = agg.progress }
                        }
                        results[idx] = (parsers[idx].formattedOutput, exitCode)
                        activeCount = max(0, activeCount - 1)
                        self.activeWorkerCount = activeCount
                        if exitCode != 0 && !failed {
                            failed = true
                            for other in self.runningProcesses.values where other.isRunning {
                                other.terminate()
                            }
                        }
                        remaining -= 1
                        if remaining == 0 {
                            continuation.resume()
                        }
                    }
                    self.runningProcesses[key] = process
                } catch {
                    results[idx] = (error.localizedDescription, 1)
                    failed = true
                    activeCount = max(0, activeCount - 1)
                    remaining -= 1
                    if remaining == 0 {
                        continuation.resume()
                    }
                }
            }
        }

        return (
            results,
            parsers.lazy.compactMap(\.fileListBanner).first,
            parsers.map(\.transferSummary),
            workersStartedAt
        )
    }

    private func runTrackedCommand(
        _ command: String,
        currentDirectoryURL: URL? = nil,
        standardInputData: Data? = nil,
        onOutput: (@MainActor (String) -> Void)? = nil
    ) async -> (output: String, exitCode: Int32) {
        let key = UUID()
        return await withCheckedContinuation { continuation in
            do {
                let process = try ShellHelper.startCommand(
                    command,
                    currentDirectoryURL: currentDirectoryURL,
                    standardInputData: standardInputData,
                    onOutput: onOutput
                ) { [weak self] output, exitCode in
                    self?.runningProcesses.removeValue(forKey: key)
                    continuation.resume(returning: (output, exitCode))
                }
                runningProcesses[key] = process
            } catch {
                continuation.resume(returning: (error.localizedDescription, 1))
            }
        }
    }

    private func finishRun(taskId: UUID, output: String, exitCode: Int32) {
        let cancelled = isStopping
        let status = cancelled ? "cancelled" : (exitCode == 0 ? "success" : "error")
        if let index = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[index].lastSyncDate = Date()
            tasks[index].lastSyncStatus = status
            if selectedTask?.id == taskId {
                selectedTask = tasks[index]
            }
        }
        let result = cancelled ? "Sync cancelled by user.\n" + output : output
        addLog(taskId: taskId, result: result, success: exitCode == 0 && !cancelled)
        saveTasks()
        activeControlMaster?.close()
        activeControlMaster = nil
        runningProcesses.removeAll()
        runningTaskID = nil
        runStartedAt = nil
        isStopping = false
        syncProgress = nil
        currentTransferFile = nil
        syncPhaseDescription = nil
        activeWorkerCount = 0
    }

    private static func combineSections(_ sections: [String]) -> String {
        sections
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    func stopSync() {
        guard runningTaskID != nil else { return }
        isStopping = true
        for process in runningProcesses.values where process.isRunning {
            process.terminate()
        }
        activeControlMaster?.close()
    }

    func saveTasks() {
        let fileURL = getDocumentsDirectory().appendingPathComponent(tasksFileName)
        do {
            let data = try JSONEncoder().encode(tasks)
            try data.write(to: fileURL)
            print("Tasks saved successfully to \(fileURL)")
        } catch {
            print("Failed to save tasks: \(error)")
        }
    }
    
    func loadTasks() {
        let fileURL = getDocumentsDirectory().appendingPathComponent(tasksFileName)
        do {
            let data = try Data(contentsOf: fileURL)
            tasks = try JSONDecoder().decode([SyncTask].self, from: data)
            print("Tasks loaded successfully from \(fileURL)")
        } catch {
            print("No tasks to load or failed to load tasks: \(error)")
        }
    }
    
    private func getDocumentsDirectory() -> URL {
        storageDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    
    func saveLogs() {
        let fileURL = getDocumentsDirectory().appendingPathComponent(logsFileName)
        do {
            let data = try JSONEncoder().encode(logs)
            try data.write(to: fileURL)
            print("Logs saved successfully to \(fileURL)")
        } catch {
            print("Failed to save logs: \(error)")
        }
    }
    
    func loadLogs() {
        let fileURL = getDocumentsDirectory().appendingPathComponent(logsFileName)
        do {
            let data = try Data(contentsOf: fileURL)
            logs = try JSONDecoder().decode([LogEntry].self, from: data)
            print("Logs loaded successfully from \(fileURL)")
        } catch {
            print("No logs to load or failed to load logs: \(error)")
        }
    }
    
    func addLog(taskId: UUID, result: String, success: Bool) {
        let newLog = LogEntry(id: UUID(), timestamp: Date(), taskId: taskId, result: result, success: success)
        logs.append(newLog)
        saveLogs()
    }
}
