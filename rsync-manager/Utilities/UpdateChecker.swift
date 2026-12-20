import AppKit
import Foundation

struct AppVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    let core: [Int]
    let prerelease: [String]
    let description: String

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("v-") || text.hasPrefix("V-") {
            text.removeFirst(2)
        } else if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst(1)
        }
        guard !text.isEmpty else { return nil }

        if let buildIndex = text.firstIndex(of: "+") {
            text = String(text[..<buildIndex])
        }

        let coreString: String
        let prereleaseParts: [String]
        if let dashIndex = text.firstIndex(of: "-") {
            coreString = String(text[..<dashIndex])
            let pre = String(text[text.index(after: dashIndex)...])
            guard !pre.isEmpty else { return nil }
            let parts = pre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleaseParts = parts
        } else {
            coreString = text
            prereleaseParts = []
        }

        let rawSegments = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard !rawSegments.isEmpty else { return nil }

        var parsedCore: [Int] = []
        parsedCore.reserveCapacity(rawSegments.count)
        for segment in rawSegments {
            guard !segment.isEmpty, segment.allSatisfy(\.isNumber), let value = Int(segment), value >= 0 else {
                return nil
            }
            parsedCore.append(value)
        }

        self.core = parsedCore
        self.prerelease = prereleaseParts
        self.description = text
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let l = index < lhs.core.count ? lhs.core[index] : 0
            let r = index < rhs.core.count ? rhs.core[index] : 0
            if l != r { return false }
        }
        return lhs.prerelease == rhs.prerelease
    }

    func hash(into hasher: inout Hasher) {
        var normalized = core
        while normalized.count > 1, normalized.last == 0 {
            normalized.removeLast()
        }
        hasher.combine(normalized)
        hasher.combine(prerelease)
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let l = index < lhs.core.count ? lhs.core[index] : 0
            let r = index < rhs.core.count ? rhs.core[index] : 0
            if l != r { return l < r }
        }

        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let preCount = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<preCount {
            let l = lhs.prerelease[index]
            let r = rhs.prerelease[index]
            if l == r { continue }
            if let li = Int(l), let ri = Int(r) {
                return li < ri
            }
            if Int(l) != nil { return true }
            if Int(r) != nil { return false }
            return l < r
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

enum CaskVersionParser {
    static func parseVersion(from caskContents: String) -> AppVersion? {
        for rawLine in caskContents.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let range = trimmed.range(
                of: #"^version\s+["']([^"']+)["']"#,
                options: .regularExpression
            ) else { continue }
            let matched = String(trimmed[range])
            guard let openQuote = matched.firstIndex(where: { $0 == "\"" || $0 == "'" }),
                  let closeQuote = matched.lastIndex(where: { $0 == "\"" || $0 == "'" }),
                  openQuote < closeQuote else { continue }
            let value = String(matched[matched.index(after: openQuote)..<closeQuote])
            return AppVersion(value)
        }
        return nil
    }
}

enum UpdateCheckError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case unreadableCask
    case unreadableInstalledVersion

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Received an invalid response while checking for updates."
        case .httpStatus(let code):
            return "Update server returned HTTP \(code)."
        case .unreadableCask:
            return "Could not read the latest version from the update repository."
        case .unreadableInstalledVersion:
            return "Could not determine the installed app version."
        }
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    nonisolated static let caskURL = URL(string: "https://raw.githubusercontent.com/CyberBison/homebrew-custombrew/main/Casks/rsync-manager.rb")!
    nonisolated static let websiteURL = URL(string: "https://rsync.cyberbison.dev/")!
    nonisolated static let defaultCheckInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let lastCheckDateKey = "UpdateChecker.lastCheckDate"

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(AppVersion)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var availableVersion: AppVersion?

    let currentVersion: AppVersion?
    private let defaults: UserDefaults
    private let checkInterval: TimeInterval
    private let fetchCask: @Sendable () async throws -> String
    private let openURL: @MainActor (URL) -> Void
    private var hasStarted = false
    private var timer: Timer?

    var currentVersionString: String {
        currentVersion?.description
            ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "?"
    }

    init(
        currentVersion: AppVersion? = nil,
        defaults: UserDefaults = .standard,
        checkInterval: TimeInterval = defaultCheckInterval,
        fetchCask: (@Sendable () async throws -> String)? = nil,
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        if let currentVersion {
            self.currentVersion = currentVersion
        } else {
            let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            self.currentVersion = bundleVersion.flatMap(AppVersion.init)
        }
        self.defaults = defaults
        self.checkInterval = checkInterval
        self.fetchCask = fetchCask ?? Self.defaultFetchCask
        self.openURL = openURL
    }

    static func makeAppChecker() -> UpdateChecker {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-ui-testing") {
            let env = ProcessInfo.processInfo.environment
            let defaults = env["RSYNC_TEST_PREFERENCES"].flatMap { suite -> UserDefaults? in
                suite.isEmpty ? nil : UserDefaults(suiteName: suite)
            } ?? .standard
            let stubVersion = env["RSYNC_TEST_UPDATE_VERSION"].flatMap { $0.isEmpty ? nil : $0 }
            let installedVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.0.1"
            let versionToReturn = stubVersion ?? installedVersion
            return UpdateChecker(
                defaults: defaults,
                fetchCask: {
                    """
                    cask "rsync-manager" do
                        version "\(versionToReturn)"
                    end
                    """
                }
            )
        }
        #endif
        return UpdateChecker()
    }

    nonisolated static func validateHTTPResponse(_ response: URLResponse, data: Data) throws -> String {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateCheckError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty, let body = String(data: data, encoding: .utf8) else {
            throw UpdateCheckError.unreadableCask
        }
        return body
    }

    private static let defaultFetchCask: @Sendable () async throws -> String = {
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(
            url: caskURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.setValue("rsync-manager", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        return try validateHTTPResponse(response, data: data)
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-testing") {
            if let testVersion = ProcessInfo.processInfo.environment["RSYNC_TEST_UPDATE_VERSION"],
               !testVersion.isEmpty {
                Task { await checkForUpdates(userInitiated: false) }
            }
            return
        }
        #endif

        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkAutomaticallyIfDue() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkAutomaticallyIfDue()
        }
    }

    func checkAutomaticallyIfDue(now: Date = Date()) {
        if let lastCheck = defaults.object(forKey: Self.lastCheckDateKey) as? Date,
           now.timeIntervalSince(lastCheck) < checkInterval {
            return
        }
        Task { await checkForUpdates(userInitiated: false) }
    }

    func triggerManualCheck(presentAlert: Bool = false) {
        Task { await checkForUpdates(userInitiated: true, presentAlert: presentAlert) }
    }

    func checkForUpdates(userInitiated: Bool, presentAlert: Bool = false) async {
        guard status != .checking else { return }
        guard let current = currentVersion else {
            if userInitiated {
                let message = UpdateCheckError.unreadableInstalledVersion.localizedDescription
                status = .failed(message)
                if presentAlert {
                    showAlert(title: "Unable to Check for Updates", message: message)
                }
            } else {
                status = availableVersion.map { .updateAvailable($0) } ?? .idle
            }
            return
        }

        status = .checking
        do {
            let cask = try await fetchCask()
            guard let remote = CaskVersionParser.parseVersion(from: cask) else {
                throw UpdateCheckError.unreadableCask
            }
            defaults.set(Date(), forKey: Self.lastCheckDateKey)
            if remote > current {
                availableVersion = remote
                status = .updateAvailable(remote)
            } else {
                availableVersion = nil
                status = .upToDate
                if userInitiated && presentAlert {
                    showAlert(
                        title: "You’re Up to Date",
                        message: "Rsync Manager \(current) is the latest version available."
                    )
                }
            }
        } catch {
            if userInitiated {
                let message = Self.userFacingMessage(for: error)
                status = .failed(message)
                if presentAlert {
                    showAlert(title: "Unable to Check for Updates", message: message)
                }
            } else {
                status = availableVersion.map { .updateAvailable($0) } ?? .idle
            }
        }
    }

    func openDownloadPage() {
        openURL(Self.websiteURL)
    }

    private static func userFacingMessage(for error: Error) -> String {
        if let updateError = error as? UpdateCheckError {
            return updateError.localizedDescription
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return "No internet connection. Please try again when you’re online."
            case .timedOut:
                return "The update check timed out. Please try again later."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost:
                return "Could not reach the update server. Please try again later."
            default:
                break
            }
        }
        return error.localizedDescription
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
