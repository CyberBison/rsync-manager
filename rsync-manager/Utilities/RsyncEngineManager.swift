import Combine
import Foundation

enum RsyncEnginePreference: String, Codable, CaseIterable, Identifiable {
    case automatic
    case homebrew
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .homebrew: "Homebrew rsync"
        case .system: "System rsync (/usr/bin/rsync)"
        }
    }
}

struct RsyncEngineInfo: Equatable {
    enum Kind: String, Equatable {
        case homebrewGNU
        case systemOpenRsync
    }

    let path: String
    let kind: Kind
    let isGNU3: Bool
    let versionSummary: String

    var supportsInfoProgress2: Bool { isGNU3 }

    static let fallbackSystem = RsyncEngineInfo(
        path: "/usr/bin/rsync",
        kind: .systemOpenRsync,
        isGNU3: false,
        versionSummary: "Apple openrsync (protocol 29)"
    )

    static func parseVersionOutput(_ output: String, path: String) -> RsyncEngineInfo {
        let lower = output.lowercased()
        let proto = firstCapture(in: output, pattern: #"protocol\s+version\s+(\d+)"#)

        if lower.contains("openrsync") {
            let protoLabel = proto ?? "29"
            return RsyncEngineInfo(
                path: path,
                kind: .systemOpenRsync,
                isGNU3: false,
                versionSummary: "Apple openrsync (protocol \(protoLabel))"
            )
        }

        if let versionMatch = firstCapture(in: output, pattern: #"rsync\s+version\s+(\d+\.\d+(?:\.\d+)?)"#) {
            let major = Int(versionMatch.split(separator: ".").first ?? "") ?? 0
            let isGNU3 = major >= 3
            let summary = proto.map { "GNU rsync \(versionMatch) (protocol \($0))" } ?? "GNU rsync \(versionMatch)"
            return RsyncEngineInfo(
                path: path,
                kind: isGNU3 ? .homebrewGNU : .systemOpenRsync,
                isGNU3: isGNU3,
                versionSummary: summary
            )
        }

        return RsyncEngineInfo(
            path: path,
            kind: .systemOpenRsync,
            isGNU3: false,
            versionSummary: "rsync (\(path))"
        )
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }
}

@MainActor
final class RsyncEngineManager: ObservableObject {
    static let preferenceKey = "io.cyberbison.rsync-manager.rsyncEnginePreference"
    static let defaultHomebrewPaths = ["/opt/homebrew/bin/rsync", "/usr/local/bin/rsync"]
    static let defaultSystemPath = "/usr/bin/rsync"

    @Published var preference: RsyncEnginePreference {
        didSet {
            if preference == .homebrew && !isHomebrewInstalled {
                preference = .automatic
                return
            }
            userDefaults.set(preference.rawValue, forKey: Self.preferenceKey)
        }
    }
    @Published private(set) var detectedHomebrewEngine: RsyncEngineInfo?
    @Published private(set) var systemEngine: RsyncEngineInfo

    private let userDefaults: UserDefaults
    private let homebrewCandidatePaths: [String]
    private let systemPath: String
    private let isExecutable: (String) -> Bool
    private let versionRunner: (String) -> String?

    init(
        userDefaults: UserDefaults = .standard,
        homebrewCandidatePaths: [String] = defaultHomebrewPaths,
        systemPath: String = defaultSystemPath,
        isExecutable: ((String) -> Bool)? = nil,
        versionRunner: ((String) -> String?)? = nil
    ) {
        self.userDefaults = userDefaults
        self.homebrewCandidatePaths = homebrewCandidatePaths
        self.systemPath = systemPath
        self.isExecutable = isExecutable ?? { FileManager.default.isExecutableFile(atPath: $0) }
        self.versionRunner = versionRunner ?? Self.runVersionCommand(at:)

        let savedRaw = userDefaults.string(forKey: Self.preferenceKey)
        self.preference = savedRaw.flatMap(RsyncEnginePreference.init(rawValue:)) ?? .automatic

        self.systemEngine = RsyncEngineInfo(
            path: systemPath,
            kind: .systemOpenRsync,
            isGNU3: false,
            versionSummary: RsyncEngineInfo.fallbackSystem.versionSummary
        )
        refresh()
    }

    var isHomebrewInstalled: Bool {
        detectedHomebrewEngine != nil
    }

    var availablePreferences: [RsyncEnginePreference] {
        isHomebrewInstalled ? [.automatic, .homebrew, .system] : [.automatic, .system]
    }

    var activeEngine: RsyncEngineInfo {
        switch preference {
        case .automatic, .homebrew:
            return detectedHomebrewEngine ?? systemEngine
        case .system:
            return systemEngine
        }
    }

    func refresh() {
        var foundHomebrew: RsyncEngineInfo?
        for candidate in homebrewCandidatePaths where isExecutable(candidate) {
            if let output = versionRunner(candidate), !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                foundHomebrew = RsyncEngineInfo.parseVersionOutput(output, path: candidate)
            } else {
                foundHomebrew = RsyncEngineInfo(
                    path: candidate,
                    kind: .homebrewGNU,
                    isGNU3: false,
                    versionSummary: "Homebrew rsync (\(candidate))"
                )
            }
            break
        }
        detectedHomebrewEngine = foundHomebrew

        if isExecutable(systemPath),
           let output = versionRunner(systemPath),
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            systemEngine = RsyncEngineInfo.parseVersionOutput(output, path: systemPath)
        } else {
            systemEngine = RsyncEngineInfo(
                path: systemPath,
                kind: .systemOpenRsync,
                isGNU3: false,
                versionSummary: RsyncEngineInfo.fallbackSystem.versionSummary
            )
        }

        if !isHomebrewInstalled && preference == .homebrew {
            preference = .automatic
        }
    }

    private static func runVersionCommand(at path: String) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
}
