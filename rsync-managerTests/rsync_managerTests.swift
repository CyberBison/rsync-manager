import Foundation
import Testing
@testable import rsync_manager

struct rsync_managerTests {
    @Test func legacyProfileStillLoads() throws {
        let data = Data("""
        {"id":"AA747039-EA72-4BDA-BA78-5D4D50604121","name":"Backup","source":"/a","destination":"/b","isActive":true}
        """.utf8)
        let profile = try JSONDecoder().decode(SyncTask.self, from: data)
        #expect(profile.arguments == "-av --delete")
        #expect(profile.parallelTransfers == 1)
        #expect(try JSONDecoder().decode(SyncTask.self, from: JSONEncoder().encode(profile)) == profile)
    }

    @Test func parallelTransfersClampsOnDecode() throws {
        let lowData = Data("""
        {"id":"AA747039-EA72-4BDA-BA78-5D4D50604121","name":"Low","source":"/a","destination":"/b","isActive":true,"parallelTransfers":0}
        """.utf8)
        let highData = Data("""
        {"id":"AA747039-EA72-4BDA-BA78-5D4D50604122","name":"High","source":"/a","destination":"/b","isActive":true,"parallelTransfers":32}
        """.utf8)
        #expect(try JSONDecoder().decode(SyncTask.self, from: lowData).parallelTransfers == 1)
        #expect(try JSONDecoder().decode(SyncTask.self, from: highData).parallelTransfers == 8)
    }

    @Test func shellPathsRemainLiteral() throws {
        let path = "/tmp/it's a folder/$(echo should-not-expand);name"
        let output = try ShellHelper.runCommand("printf %s \(ShellHelper.quote(path))")
        #expect(output == path)
    }

    @Test func legacyErrorLogsArePresentedAsFailures() {
        let log = LogEntry(id: UUID(), timestamp: Date(), taskId: UUID(), result: "rsync error: permission denied", success: true)
        #expect(log.displayStatus == "error")
    }

    @MainActor @Test func engineManagerParsesVersionsAndAutoPrefersHomebrew() throws {
        let suiteName = "RsyncEngineTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gnuInfo = RsyncEngineInfo.parseVersionOutput(
            "rsync  version 3.4.1  protocol version 32\nCopyright (C) 1996-2025",
            path: "/opt/homebrew/bin/rsync"
        )
        #expect(gnuInfo.kind == .homebrewGNU)
        #expect(gnuInfo.isGNU3)
        #expect(gnuInfo.supportsInfoProgress2)
        #expect(gnuInfo.versionSummary == "GNU rsync 3.4.1 (protocol 32)")

        let openInfo = RsyncEngineInfo.parseVersionOutput(
            "openrsync: protocol version 29\nrsync version 2.6.9 compatible",
            path: "/usr/bin/rsync"
        )
        #expect(openInfo.kind == .systemOpenRsync)
        #expect(!openInfo.isGNU3)
        #expect(!openInfo.supportsInfoProgress2)
        #expect(openInfo.versionSummary == "Apple openrsync (protocol 29)")

        // Automatic prefers Homebrew when installed
        let manager = RsyncEngineManager(
            userDefaults: defaults,
            homebrewCandidatePaths: ["/opt/homebrew/bin/rsync"],
            systemPath: "/usr/bin/rsync",
            isExecutable: { _ in true },
            versionRunner: { path in
                path.contains("homebrew")
                    ? "rsync  version 3.4.1  protocol version 32"
                    : "openrsync: protocol version 29"
            }
        )
        #expect(manager.preference == .automatic)
        #expect(RsyncEnginePreference.automatic.title == "Automatic")
        #expect(manager.isHomebrewInstalled)
        #expect(manager.availablePreferences == [.automatic, .homebrew, .system])
        #expect(manager.activeEngine.path == "/opt/homebrew/bin/rsync")

        manager.preference = .homebrew
        #expect(manager.preference == .homebrew)
        #expect(manager.activeEngine.path == "/opt/homebrew/bin/rsync")

        // Switching to system overrides and persists
        manager.preference = .system
        #expect(manager.activeEngine.path == "/usr/bin/rsync")

        let reloaded = RsyncEngineManager(
            userDefaults: defaults,
            homebrewCandidatePaths: ["/opt/homebrew/bin/rsync"],
            systemPath: "/usr/bin/rsync",
            isExecutable: { _ in true },
            versionRunner: { path in
                path.contains("homebrew")
                    ? "rsync  version 3.4.1  protocol version 32"
                    : "openrsync: protocol version 29"
            }
        )
        #expect(reloaded.preference == .system)
        #expect(reloaded.activeEngine.path == "/usr/bin/rsync")

        // Falls back to system and hides/resets Homebrew preference when uninstalled
        defaults.set(RsyncEnginePreference.homebrew.rawValue, forKey: RsyncEngineManager.preferenceKey)
        let noHomebrew = RsyncEngineManager(
            userDefaults: defaults,
            homebrewCandidatePaths: ["/opt/homebrew/bin/rsync"],
            systemPath: "/usr/bin/rsync",
            isExecutable: { $0 == "/usr/bin/rsync" },
            versionRunner: { _ in "openrsync: protocol version 29" }
        )
        #expect(!noHomebrew.isHomebrewInstalled)
        #expect(noHomebrew.availablePreferences == [.automatic, .system])
        #expect(noHomebrew.preference == .automatic)
        noHomebrew.preference = .homebrew
        #expect(noHomebrew.preference == .automatic)
        #expect(noHomebrew.activeEngine.path == "/usr/bin/rsync")
    }

    @Test func progressParserHandlesGNUProgress2AndOpenRsync() {
        var gnu = RsyncProgressParser(mode: .gnuProgress2)
        gnu.ingest("1,250 files...\r")
        #expect(gnu.scannedFileCount == 1250)
        #expect(gnu.formattedOutput.isEmpty)
        gnu.ingest("    123,456,789  42%   12.34MB/s    0:00:15 (xfr#18, to-chk=50/1250)\r")
        #expect(gnu.progress == 0.42)
        #expect(gnu.completedFileCount == 18)
        #expect(gnu.completedFileBytes == 123_456_789)
        gnu.ingest("docs/notes.txt\n")
        gnu.finish()
        #expect(gnu.formattedOutput == "docs/notes.txt\n")

        var gnu35 = RsyncProgressParser(mode: .gnuProgress2)
        gnu35.ingest("         10,000B  50%       0B/s    0:00:00 (xfr#1, to-chk=2/4)\r")
        #expect(gnu35.progress == 0.5)
        #expect(gnu35.completedFileBytes == 10_000)
        #expect(gnu35.completedFileCount == 1)

        var open = RsyncProgressParser(mode: .openrsync)
        open.ingest("Transfer starting: 3 files\nfile1.txt\n 32768 50% 32.00KB/s 00:00:01\r")
        #expect(open.currentTransferFile == "file1.txt")
        #expect(open.currentFileBytesTransferred == 32768)
        #expect(open.progress == 0.25)
        open.ingest(" 65536 100% 64.00KB/s 00:00:01 (xfer#1, to-check=1/3)\n")
        open.finish()
        #expect(open.completedFileBytes == 65536)
        #expect(open.completedFileCount == 1)
        #expect(open.progress == 0.5)
        #expect(open.formattedOutput == "Transfer starting: 3 files\nfile1.txt\n")

        let gnuEngine = RsyncEngineInfo(path: "/opt/homebrew/bin/rsync", kind: .homebrewGNU, isGNU3: true, versionSummary: "GNU rsync 3.4.1 (protocol 32)")
        #expect(RsyncProgressParser.decorateArguments("-av", engine: gnuEngine) == "-av --info=flist2,progress2")
        #expect(RsyncProgressParser.decorateArguments("-av", engine: gnuEngine, forParallelWorker: true) == "--progress -av")
    }

    @Test func progressParserHandlesGNUWorkerConsideredCountsAndAggregation() {
        var worker1 = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        worker1.ingest("receiving file list ... \n 0 files...\r43,290 files to consider\n")
        #expect(worker1.totalConsideredFiles == 43_290)
        #expect(worker1.scannedFileCount == 43_290)
        #expect(worker1.currentTransferFile == nil)
        #expect(worker1.fileListBanner == "receiving file list ...")
        #expect(worker1.formattedOutput.isEmpty)

        var worker2 = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        worker2.ingest(" 0 files...\r43,290 files to consider\n")

        let scanning = RsyncProgressParser.aggregateParallelProgress(
            parsers: [worker1, worker2],
            bucketCounts: [100, 100]
        )
        #expect(!scanning.hasStartedTransfer)
        #expect(scanning.progress == nil)
        #expect(scanning.scannedFiles == 86_580)
        #expect(scanning.totalFiles == 86_580)

        worker1.ingest("a.txt\n         10,000B 100%    1.00MB/s    0:00:00 (xfr#1, to-chk=33290/43290)\r         10,000B 100%    1.00MB/s    0:00:00 (xfr#1, to-chk=33290/43290)\n")
        #expect(worker1.completedFileBytes == 10_000)
        #expect(worker1.completedFileCount == 1)
        #expect(worker1.completedCheckCount == 10_000)

        worker2.ingest("b.txt\n         20,000B 100%    2.00MB/s    0:00:00 (xfr#1, to-chk=10000/43290)\n")
        let midpoint = RsyncProgressParser.aggregateParallelProgress(
            parsers: [worker1, worker2],
            bucketCounts: [100, 100]
        )
        #expect(midpoint.hasStartedTransfer)
        #expect(midpoint.totalFiles == 86_580)
        #expect(midpoint.progress == 0.5)

        worker1.markWorkerFinished(fallbackTotal: 100)
        worker2.markWorkerFinished(fallbackTotal: 100)
        let done = RsyncProgressParser.aggregateParallelProgress(
            parsers: [worker1, worker2],
            bucketCounts: [100, 100]
        )
        #expect(done.progress == 1.0)
    }

    @Test func progressParserSeparatesFileListBannerAndKeepsErrors() {
        var errorParser = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        errorParser.ingest("receiving file list ... rsync: [sender] change_dir \"/x\" failed: No such file or directory (2)\n")
        #expect(errorParser.fileListBanner == "receiving file list ...")
        #expect(errorParser.formattedOutput == "rsync: [sender] change_dir \"/x\" failed: No such file or directory (2)\n")

        var pushParser = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        pushParser.ingest("building file list ... done\nfile.txt\n")
        #expect(pushParser.fileListBanner == "building file list ...")
        #expect(pushParser.formattedOutput == "file.txt\n")

        var defaultParser = RsyncProgressParser(mode: .openrsync)
        defaultParser.ingest("receiving file list ... \n")
        #expect(defaultParser.formattedOutput == "receiving file list ... \n")
        #expect(defaultParser.fileListBanner == nil)

        #expect(RsyncProgressParser.combineWorkerOutputs(banner: "receiving file list ...", outputs: ["a.txt\n", "", "b.txt\n"]) == "receiving file list ...\na.txt\nb.txt")
        #expect(RsyncProgressParser.combineWorkerOutputs(banner: nil, outputs: ["a.txt\n", "", "b.txt\n"]) == "a.txt\nb.txt")

        #expect(RsyncProgressParser.scanningPhaseText(scannedFiles: 0) == "Scanning files…")
        #expect(RsyncProgressParser.scanningPhaseText(scannedFiles: 86_580) == "Scanning files (\(86_580.formatted()) found)…")
    }

    @Test func progressParserSumsWorkerTransferSummaries() {
        var worker1 = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        worker1.ingest("a.txt\n\nsent 17,249 bytes  received 1,161 bytes  12,273.33 bytes/sec\ntotal size is 96,278  speedup is 5.23\n")
        #expect(worker1.formattedOutput == "a.txt\n\n")
        #expect(worker1.transferSummary == RsyncProgressParser.TransferSummary(
            sentBytes: 17_249,
            receivedBytes: 1_161,
            totalSizeBytes: 96_278,
            hasSentReceived: true,
            hasTotalSize: true
        ))

        var worker2 = RsyncProgressParser(mode: .openrsync, separatesFileListBanner: true)
        worker2.ingest("b.txt\n\nsent 5123 bytes  received 42 bytes  1012745 bytes/sec\ntotal size is 5000  speedup is 0.97\n")
        #expect(worker2.formattedOutput == "b.txt\n\n")

        let summary = RsyncProgressParser.formatCombinedSummary(
            summaries: [worker1.transferSummary, worker2.transferSummary],
            elapsedSeconds: 2.0
        )
        #expect(summary == "sent 22,372 bytes  received 1,203 bytes  11,787.50 bytes/sec\ntotal size is 101,278  speedup is 4.30")

        let combined = RsyncProgressParser.combineWorkerOutputs(
            banner: "receiving file list ...",
            outputs: [worker1.formattedOutput, worker2.formattedOutput],
            summary: summary
        )
        #expect(combined == "receiving file list ...\na.txt\nb.txt\n\nsent 22,372 bytes  received 1,203 bytes  11,787.50 bytes/sec\ntotal size is 101,278  speedup is 4.30")

        let finalizeSummary = RsyncProgressParser.TransferSummary(
            sentBytes: 100,
            receivedBytes: 25,
            totalSizeBytes: 100_000,
            hasSentReceived: true,
            hasTotalSize: true
        )
        let withFinalize = RsyncProgressParser.formatCombinedSummary(
            summaries: [worker1.transferSummary, worker2.transferSummary],
            finalizationSummary: finalizeSummary,
            elapsedSeconds: 2.0
        )
        #expect(withFinalize == "sent 22,472 bytes  received 1,228 bytes  11,850.00 bytes/sec\ntotal size is 100,000  speedup is 4.22")

        var defaultParser = RsyncProgressParser(mode: .openrsync)
        defaultParser.ingest("a.txt\nsent 100 bytes  received 20 bytes  1,200.00 bytes/sec\ntotal size is 100  speedup is 0.83\n")
        #expect(defaultParser.formattedOutput == "a.txt\nsent 100 bytes  received 20 bytes  1,200.00 bytes/sec\ntotal size is 100  speedup is 0.83\n")
    }

    @Test func parallelPlannerParsesDiscoveryAndBalancesBuckets() {
        #expect(ParallelSyncPlanner.canUseParallelTransfers(arguments: "-av --delete"))
        #expect(!ParallelSyncPlanner.canUseParallelTransfers(arguments: "-av --dry-run"))
        #expect(!ParallelSyncPlanner.canUseParallelTransfers(arguments: "-avn"))
        #expect(!ParallelSyncPlanner.canUseParallelTransfers(arguments: "-av --files-from=list.txt"))
        #expect(!ParallelSyncPlanner.canUseParallelTransfers(arguments: "-av --write-batch=b"))

        #expect(ParallelSyncPlanner.workerArguments(from: "-av --delete --delete-excluded --exclude='*.tmp'") == "-av --exclude='*.tmp'")

        let discovery = """
        Transfer starting: 6 files
        *deleting stale.txt
        cd+++++++ 96 src/
        cd+++++++ 128 src/sub dir/
        >f+++++++ 1000 src/  leading space & 'quote.txt
        <f+++++++ 50 src/sub dir/pull.txt
        cL+++++++ 5 src/link.txt
        sent 200 bytes  received 40 bytes
        total size is 1055  speedup is 4.40
        """
        let plan = ParallelSyncPlanner.parseDiscoveryOutput(
            discovery,
            source: "/tmp/src",
            destination: "/tmp/dst",
            arguments: "-av --delete"
        )
        #expect(plan.workerSource == "/tmp/src/")
        #expect(plan.workerDestination == "/tmp/dst/src/")
        #expect(plan.needsFinalizationPass)
        #expect(plan.directoriesToCreate == ["sub dir/"])
        #expect(plan.transferFiles == [
            ParallelTransferFile(relativePath: "  leading space & 'quote.txt", size: 1000),
            ParallelTransferFile(relativePath: "sub dir/pull.txt", size: 50)
        ])

        let files = [
            ParallelTransferFile(relativePath: "huge.bin", size: 1000),
            ParallelTransferFile(relativePath: "a.txt", size: 100),
            ParallelTransferFile(relativePath: "b.txt", size: 100),
            ParallelTransferFile(relativePath: "c.txt", size: 100),
            ParallelTransferFile(relativePath: "d.txt", size: 100)
        ]
        let buckets = ParallelSyncPlanner.partitionFiles(files, workerCount: 3)
        #expect(buckets.count == 3)
        #expect(buckets[0].map(\.relativePath) == ["huge.bin"])
        #expect(buckets[1].count == 2)
        #expect(buckets[2].count == 2)
    }

    @Test func parallelPlannerBuildsNulDelimitedStdinData() {
        #expect(ParallelSyncPlanner.filesFromInputData([]).isEmpty)
        let data = ParallelSyncPlanner.filesFromInputData(["a.txt", "sub dir/it's b.txt"])
        #expect(data == Data("a.txt\0sub dir/it's b.txt\0".utf8))
    }

    @Test func parallelPlannerNormalizesRemoteHomePathsForFilesFrom() {
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~/web/wiki/data/") == "user@host:web/wiki/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~/dir with spaces/data/") == "user@host:dir with spaces/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~/") == "user@host:./")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~") == "user@host:./")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~//nested/") == "user@host:nested/")

        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:/var/www/") == "user@host:/var/www/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:web/data/") == "user@host:web/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("user@host:~other/data/") == "user@host:~other/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("~/Documents/data/") == "~/Documents/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("/tmp/data/") == "/tmp/data/")
        #expect(ParallelSyncPlanner.normalizeRemoteHomePath("rsync://host/module/~/data/") == "rsync://host/module/~/data/")

        let trailingPlan = ParallelSyncPlanner.parseDiscoveryOutput(
            ">f+++++++ 42 page.txt\n",
            source: "nethouse@host:~/web/wiki/data/",
            destination: "/tmp/dst/",
            arguments: "-av"
        )
        #expect(trailingPlan.workerSource == "nethouse@host:web/wiki/data/")
        #expect(trailingPlan.workerDestination == "/tmp/dst/")

        let noTrailingPlan = ParallelSyncPlanner.parseDiscoveryOutput(
            ">f+++++++ 42 wiki/page.txt\n",
            source: "nethouse@host:~/web/wiki",
            destination: "/tmp/dst/",
            arguments: "-av"
        )
        #expect(noTrailingPlan.workerSource == "nethouse@host:web/wiki/")
        #expect(noTrailingPlan.workerDestination == "/tmp/dst/wiki/")

        let homeOnlyPlan = ParallelSyncPlanner.parseDiscoveryOutput(
            ">f+++++++ 42 notes.txt\n",
            source: "nethouse@host:~",
            destination: "/tmp/dst/",
            arguments: "-av"
        )
        #expect(homeOnlyPlan.workerSource == "nethouse@host:./")
        #expect(homeOnlyPlan.workerDestination == "/tmp/dst/")
    }

    @MainActor @Test func startCommandStreamsStandardInputData() async throws {
        let payload = Data("hello\0sub dir/it's b.txt\0".utf8)
        let result: (String, Int32) = try await withCheckedThrowingContinuation { continuation in
            do {
                _ = try ShellHelper.startCommand("cat", standardInputData: payload) { output, status in
                    continuation.resume(returning: (output, status))
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(result.1 == 0)
        #expect(result.0 == "hello\0sub dir/it's b.txt\0")
    }

    @MainActor @Test func parallelSyncWorksWithBothSystemAndHomebrewEngines() async throws {
        let engines: [RsyncEnginePreference] = [.system, .homebrew]
        for pref in engines {
            let suiteName = "ParEngineTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let engineManager = RsyncEngineManager(userDefaults: defaults)
            if pref == .homebrew && !engineManager.isHomebrewInstalled {
                continue
            }
            engineManager.preference = pref

            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rsync-par-eng-\(UUID().uuidString)")
            let source = directory.appendingPathComponent("source")
            let destination = directory.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: source.appendingPathComponent("sub dir"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            try Data("alpha".utf8).write(to: source.appendingPathComponent("a.txt"))
            try Data("beta".utf8).write(to: source.appendingPathComponent("sub dir/it's b.txt"))
            try Data("gamma".utf8).write(to: source.appendingPathComponent("c.txt"))

            let model = SyncTaskViewModel(storageDirectory: directory, engineManager: engineManager)
            model.addTask(
                name: "Parallel-\(pref.rawValue)",
                arguments: "-av",
                source: source.path + "/",
                destination: destination.path + "/",
                parallelTransfers: 2
            )
            model.runSync(task: try #require(model.tasks.first))
            for _ in 0..<200 where model.runningTaskID != nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(model.runningTaskID == nil)
            #expect(model.logs.last?.success == true)
            #expect(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8) == "alpha")
            #expect(try String(contentsOf: destination.appendingPathComponent("sub dir/it's b.txt"), encoding: .utf8) == "beta")
            #expect(try String(contentsOf: destination.appendingPathComponent("c.txt"), encoding: .utf8) == "gamma")
        }
    }

    @MainActor @Test func asyncCommandReportsExitStatus() async throws {
        let result: (String, Int32) = try await withCheckedThrowingContinuation { continuation in
            do {
                _ = try ShellHelper.startCommand("printf 'failure output'; exit 23") { output, status in
                    continuation.resume(returning: (output, status))
                }
            } catch { continuation.resume(throwing: error) }
        }
        #expect(result.0 == "failure output")
        #expect(result.1 == 23)
    }

    @MainActor @Test func stopTerminatesRunningProcess() async throws {
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                let process = try ShellHelper.startCommand("exec /bin/sleep 30") { _, code in
                    continuation.resume(returning: code)
                }
                process.terminate()
            } catch { continuation.resume(throwing: error) }
        }
        #expect(code != 0)
    }

    @MainActor @Test func syncCopiesFilesAndRecordsFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = directory.appendingPathComponent("source with ' quote")
        let destination = directory.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("A safe test file".utf8).write(to: source.appendingPathComponent("sample.txt"))
        let model = SyncTaskViewModel(storageDirectory: directory)
        model.addTask(name: "Integration", arguments: "-av", source: source.path + "/", destination: destination.path)
        model.runSync(task: try #require(model.tasks.first))
        for _ in 0..<100 where model.runningTaskID != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.runningTaskID == nil)
        #expect(model.logs.last?.success == true)
        #expect(try String(contentsOf: destination.appendingPathComponent("sample.txt"), encoding: .utf8) == "A safe test file")
        var missingSource = try #require(model.tasks.first)
        missingSource.source = directory.appendingPathComponent("missing").path
        model.runSync(task: missingSource)
        for _ in 0..<100 where model.runningTaskID != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.logs.last?.success == false)
        #expect(model.tasks.first?.lastSyncStatus == "error")
    }

    @MainActor @Test func parallelOneWaySyncTransfersMultipleFilesHandlesDeletesAndSymlinks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rsync-par-\(UUID().uuidString)")
        let source = directory.appendingPathComponent("source")
        let destination = directory.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("nested dir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for i in 0..<8 {
            let folder = i % 2 == 0 ? source : source.appendingPathComponent("nested dir")
            let name = i == 0 ? "it's file 0.txt" : "file_\(i).txt"
            try Data("payload-\(i)".utf8).write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("link.txt").path, withDestinationPath: "it's file 0.txt")
        try Data("stale".utf8).write(to: destination.appendingPathComponent("stale.txt"))

        let model = SyncTaskViewModel(storageDirectory: directory)
        model.addTask(
            name: "ParallelSync",
            arguments: "-av --delete",
            source: source.path + "/",
            destination: destination.path + "/",
            parallelTransfers: 4
        )

        model.runSync(task: try #require(model.tasks.first))
        for _ in 0..<200 where model.runningTaskID != nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(model.runningTaskID == nil)
        #expect(model.syncProgress == nil)
        #expect(model.logs.count == 1)
        #expect(model.logs.last?.success == true)
        let result = model.logs.last?.result ?? ""
        #expect(result.contains("=== Worker") == false)
        #expect(result.contains("=== Finalize") == false)
        #expect(result.components(separatedBy: "building file list").count <= 2)
        #expect(result.components(separatedBy: "sent ").count == 2)
        #expect(result.components(separatedBy: "total size is ").count == 2)
        #expect(model.tasks.first?.lastSyncStatus == "success")
        #expect(try String(contentsOf: destination.appendingPathComponent("it's file 0.txt"), encoding: .utf8) == "payload-0")
        #expect(try String(contentsOf: destination.appendingPathComponent("nested dir/file_1.txt"), encoding: .utf8) == "payload-1")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("stale.txt").path))
        let linkTarget = try FileManager.default.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("link.txt").path)
        #expect(linkTarget == "it's file 0.txt")
    }

    @MainActor @Test func parallelSyncStopCancelsAllWorkers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rsync-par-cancel-\(UUID().uuidString)")
        let source = directory.appendingPathComponent("source")
        let destination = directory.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for i in 0..<4 {
            try Data(repeating: UInt8(65 + i), count: 128 * 1024).write(to: source.appendingPathComponent("big_\(i).bin"))
        }

        let model = SyncTaskViewModel(storageDirectory: directory)
        model.addTask(
            name: "ParallelCancel",
            arguments: "-av --bwlimit=8",
            source: source.path + "/",
            destination: destination.path + "/",
            parallelTransfers: 4
        )

        model.runSync(task: try #require(model.tasks.first))
        for _ in 0..<100 where model.activeWorkerCount == 0 && model.runningTaskID != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        model.stopSync()
        for _ in 0..<200 where model.runningTaskID != nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(model.runningTaskID == nil)
        #expect(model.tasks.first?.lastSyncStatus == "cancelled")
        #expect(model.logs.last?.success == false)
        #expect(model.logs.last?.result.contains("Sync cancelled by user.") == true)
    }

    @MainActor @Test func profilesPersistWithoutChangingTheirSchema() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = SyncTaskViewModel(storageDirectory: directory)
        model.addTask(name: "Photos", arguments: "-av --exclude='*.tmp'", source: "/source/", destination: "/destination")
        model.saveTasks()
        let restored = SyncTaskViewModel(storageDirectory: directory)
        #expect(restored.tasks == model.tasks)
        let original = try #require(restored.tasks.first)
        restored.updateTask(original, name: "Renamed", arguments: "--dry-run", source: "/new/", destination: "/backup")
        #expect(restored.tasks.first?.id == original.id)
        #expect(restored.tasks.first?.arguments == "--dry-run")
    }

    @MainActor @Test func gnuRsyncUsesCurrentDirectoryAndDotForLocalDestination() throws {
        let suiteName = "GNUDestTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rsync-gnu-cwd-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("src", isDirectory: true)
        let existingDir = root.appendingPathComponent("existing_dst", isDirectory: true)
        let newDir = root.appendingPathComponent("new_dst", isDirectory: true)
        let dryRunDir = root.appendingPathComponent("dry_run_dst", isDirectory: true)
        let regularFile = root.appendingPathComponent("target.txt")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: regularFile)
        defer { try? FileManager.default.removeItem(at: root) }

        let engineManager = RsyncEngineManager(
            userDefaults: defaults,
            homebrewCandidatePaths: ["/opt/homebrew/bin/rsync"],
            systemPath: "/usr/bin/rsync",
            isExecutable: { _ in true },
            versionRunner: { path in
                path.contains("homebrew")
                    ? "rsync  version 3.5.2  protocol version 32"
                    : "openrsync: protocol version 29"
            }
        )
        engineManager.preference = .homebrew
        let model = SyncTaskViewModel(storageDirectory: root, engineManager: engineManager)

        let existing = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: existingDir.path + "/",
            arguments: "-av"
        )
        #expect(existing.destination == ".")
        #expect(existing.currentDirectoryURL?.standardizedFileURL.path == existingDir.standardizedFileURL.path)

        let created = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: newDir.path,
            arguments: "-av"
        )
        #expect(created.destination == ".")
        #expect(created.currentDirectoryURL?.standardizedFileURL.path == newDir.standardizedFileURL.path)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: newDir.path, isDirectory: &isDir) && isDir.boolValue)

        let dryRun = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: dryRunDir.path,
            arguments: "-av --dry-run"
        )
        #expect(dryRun.destination == dryRunDir.path)
        #expect(dryRun.currentDirectoryURL == nil)
        #expect(!FileManager.default.fileExists(atPath: dryRunDir.path))

        let shortDryRun = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: dryRunDir.path,
            arguments: "-avn"
        )
        #expect(shortDryRun.destination == dryRunDir.path)
        #expect(shortDryRun.currentDirectoryURL == nil)
        #expect(!FileManager.default.fileExists(atPath: dryRunDir.path))

        let remote = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: "backup@studio.local:/archive/docs/",
            arguments: "-av"
        )
        #expect(remote.destination == "backup@studio.local:/archive/docs/")
        #expect(remote.currentDirectoryURL == nil)

        let fileResult = model.resolveGNU3LocalDestination(
            source: source.path + "/a.txt",
            destination: regularFile.path,
            arguments: "-av"
        )
        #expect(fileResult.destination == regularFile.path)
        #expect(fileResult.currentDirectoryURL == nil)

        engineManager.preference = .system
        let systemResult = model.resolveGNU3LocalDestination(
            source: source.path + "/",
            destination: existingDir.path,
            arguments: "-av"
        )
        #expect(systemResult.destination == existingDir.path)
        #expect(systemResult.currentDirectoryURL == nil)
    }
}
