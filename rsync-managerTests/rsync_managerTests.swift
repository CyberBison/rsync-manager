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
        #expect(try JSONDecoder().decode(SyncTask.self, from: JSONEncoder().encode(profile)) == profile)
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

    @Test func appVersionParsingAndComparison() throws {
        #expect(try #require(AppVersion("2.0.1")) < #require(AppVersion("2.0.2")))
        #expect(try #require(AppVersion("2.0.1")) < #require(AppVersion("2.1")))
        #expect(try #require(AppVersion("2.0")) == #require(AppVersion("2.0.0")))
        #expect(try #require(AppVersion("2.1.0-beta.1")) < #require(AppVersion("2.1.0")))
        #expect(try #require(AppVersion("2.1.0-beta.2")) < #require(AppVersion("2.1.0-beta.10")))
        #expect(try #require(AppVersion("v2.0.1")) == #require(AppVersion("2.0.1")))
        #expect(try #require(AppVersion("v-2.0.1")) == #require(AppVersion("2.0.1")))
        #expect(try #require(AppVersion("2.0.1+build.42")) == #require(AppVersion("2.0.1")))
        #expect(AppVersion("") == nil)
        #expect(AppVersion("v") == nil)
        #expect(AppVersion("2.0.x") == nil)
        #expect(AppVersion("2..0") == nil)
        #expect(AppVersion("2.0.0-") == nil)
    }

    @Test func caskVersionParserHandlesRealAndEdgeCases() {
        let realCask = """
        cask "rsync-manager" do
            version "2.0.1"
            sha256 "475a6f6ba4e12e4b1bcf0b4c9b8c40967d4397db44c5fa0e4471a1fc2c7abd39"

            url "https://rsync.cyberbison.dev/rsync-manager.dmg"
            name "Rsync Manager"
        end
        """
        #expect(CaskVersionParser.parseVersion(from: realCask) == AppVersion("2.0.1"))

        let commentedAndSingleQuoted = """
        cask "rsync-manager" do
            # version "9.9.9"
              version   '2.3.0'
        end
        """
        #expect(CaskVersionParser.parseVersion(from: commentedAndSingleQuoted) == AppVersion("2.3.0"))
        #expect(CaskVersionParser.parseVersion(from: "cask \"rsync-manager\" do\nend") == nil)
        #expect(CaskVersionParser.parseVersion(from: "version \"invalid\"") == nil)
    }

    @Test func validateHTTPResponseChecksStatusAndBody() throws {
        let url = UpdateChecker.caskURL
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        #expect(try UpdateChecker.validateHTTPResponse(ok, data: Data("version \"2.0.2\"".utf8)) == "version \"2.0.2\"")

        for code in [404, 429, 500, 503] {
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
            #expect(throws: UpdateCheckError.httpStatus(code)) {
                try UpdateChecker.validateHTTPResponse(response, data: Data("err".utf8))
            }
        }

        let nonHTTP = URLResponse(url: url, mimeType: "text/plain", expectedContentLength: 0, textEncodingName: nil)
        #expect(throws: UpdateCheckError.invalidResponse) {
            try UpdateChecker.validateHTTPResponse(nonHTTP, data: Data("version \"2.0.2\"".utf8))
        }

        #expect(throws: UpdateCheckError.unreadableCask) {
            try UpdateChecker.validateHTTPResponse(ok, data: Data())
        }

        #expect(throws: UpdateCheckError.unreadableCask) {
            try UpdateChecker.validateHTTPResponse(ok, data: Data([0xFF, 0xFE]))
        }
    }

    @MainActor @Test func updateCheckerDetectsNewerVersionAndOpensWebsite() async throws {
        let suite = "rsync_managerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var openedURL: URL?
        let checker = UpdateChecker(
            currentVersion: AppVersion("2.0.1"),
            defaults: defaults,
            fetchCask: { "version \"2.1.0\"" },
            openURL: { openedURL = $0 }
        )

        await checker.checkForUpdates(userInitiated: false)
        #expect(checker.availableVersion == AppVersion("2.1.0"))
        #expect(checker.status == .updateAvailable(try #require(AppVersion("2.1.0"))))
        #expect(defaults.object(forKey: UpdateChecker.lastCheckDateKey) as? Date != nil)

        checker.openDownloadPage()
        #expect(openedURL == UpdateChecker.websiteURL)
    }

    @MainActor @Test func updateCheckerReportsUpToDateForSameOrOlderVersion() async throws {
        let suite = "rsync_managerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let sameChecker = UpdateChecker(
            currentVersion: AppVersion("2.0.1"),
            defaults: defaults,
            fetchCask: { "version \"2.0.1\"" }
        )
        await sameChecker.checkForUpdates(userInitiated: true)
        #expect(sameChecker.status == .upToDate)
        #expect(sameChecker.availableVersion == nil)

        let olderChecker = UpdateChecker(
            currentVersion: AppVersion("2.0.1"),
            defaults: defaults,
            fetchCask: { "version \"2.0.0\"" }
        )
        await olderChecker.checkForUpdates(userInitiated: true)
        #expect(olderChecker.status == .upToDate)
        #expect(olderChecker.availableVersion == nil)
    }

    @MainActor @Test func updateCheckerHandlesOfflineHTTPErrorsAndMalformedCask() async throws {
        let suite = "rsync_managerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let cases: [@Sendable () async throws -> String] = [
            { throw URLError(.notConnectedToInternet) },
            { throw UpdateCheckError.httpStatus(503) },
            { "not a valid cask file" }
        ]

        for fetch in cases {
            defaults.removeObject(forKey: UpdateChecker.lastCheckDateKey)
            let checker = UpdateChecker(
                currentVersion: AppVersion("2.0.1"),
                defaults: defaults,
                fetchCask: fetch
            )

            await checker.checkForUpdates(userInitiated: false)
            #expect(checker.status == .idle)
            #expect(checker.availableVersion == nil)
            #expect(defaults.object(forKey: UpdateChecker.lastCheckDateKey) == nil)

            await checker.checkForUpdates(userInitiated: true)
            if case .failed(let message) = checker.status {
                #expect(!message.isEmpty)
            } else {
                Issue.record("Expected failed status for manual check, got \(checker.status)")
            }
            #expect(defaults.object(forKey: UpdateChecker.lastCheckDateKey) == nil)
        }
    }

    @MainActor @Test func updateCheckerPreservesKnownUpdateWhenBackgroundCheckFails() async throws {
        let suite = "rsync_managerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class Counter: @unchecked Sendable { var value = 0 }
        let calls = Counter()
        let checker = UpdateChecker(
            currentVersion: AppVersion("2.0.1"),
            defaults: defaults,
            fetchCask: {
                calls.value += 1
                if calls.value == 1 { return "version \"2.2.0\"" }
                throw URLError(.notConnectedToInternet)
            }
        )

        await checker.checkForUpdates(userInitiated: false)
        #expect(checker.availableVersion == AppVersion("2.2.0"))

        await checker.checkForUpdates(userInitiated: false)
        #expect(checker.availableVersion == AppVersion("2.2.0"))
        #expect(checker.status == .updateAvailable(try #require(AppVersion("2.2.0"))))

        await checker.checkForUpdates(userInitiated: true)
        #expect(checker.availableVersion == AppVersion("2.2.0"))
        if case .failed = checker.status {
            // Expected
        } else {
            Issue.record("Expected failed status on manual offline check")
        }
    }

    @MainActor @Test func updateCheckerRespectsCheckInterval() async throws {
        let suite = "rsync_managerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date()
        defaults.set(now.addingTimeInterval(-3600), forKey: UpdateChecker.lastCheckDateKey)

        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()
        let checker = UpdateChecker(
            currentVersion: AppVersion("2.0.1"),
            defaults: defaults,
            checkInterval: UpdateChecker.defaultCheckInterval,
            fetchCask: {
                flag.called = true
                return "version \"2.9.0\""
            }
        )

        checker.checkAutomaticallyIfDue(now: now)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!flag.called)

        checker.checkAutomaticallyIfDue(now: now.addingTimeInterval(UpdateChecker.defaultCheckInterval))
        for _ in 0..<40 where checker.availableVersion == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(flag.called)
        #expect(checker.availableVersion == AppVersion("2.9.0"))
    }
}
