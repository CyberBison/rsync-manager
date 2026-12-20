import Foundation

enum RsyncProgressMode {
    case openrsync
    case gnuProgress2
}

struct RsyncProgressParser {
    struct TransferSummary: Equatable {
        var sentBytes: Int64 = 0
        var receivedBytes: Int64 = 0
        var totalSizeBytes: Int64 = 0
        var hasSentReceived: Bool = false
        var hasTotalSize: Bool = false
    }

    let mode: RsyncProgressMode
    let separatesFileListBanner: Bool
    private(set) var progress: Double?
    private(set) var scannedFileCount: Int?
    private(set) var totalConsideredFiles: Int?
    private(set) var completedCheckCount: Int = 0
    private(set) var currentFileFraction: Double = 0.0
    private(set) var hasStartedTransfer: Bool = false
    private(set) var currentTransferFile: String?
    private(set) var fileListBanner: String?
    private(set) var transferSummary = TransferSummary()
    private(set) var currentFileBytesTransferred: Int64 = 0
    private(set) var completedFileBytes: Int64 = 0
    private(set) var completedFileCount: Int = 0
    private(set) var formattedOutput = ""

    private var totalEntries: Int?
    private var completedEntries = 0
    private var lastRecordedXferCount: Int?
    private var currentSegment = ""
    private var pendingCarriageReturn = false

    init(mode: RsyncProgressMode = .openrsync, separatesFileListBanner: Bool = false) {
        self.mode = mode
        self.separatesFileListBanner = separatesFileListBanner
    }

    mutating func ingest(_ chunk: String) {
        for scalar in chunk.unicodeScalars {
            switch scalar {
            case "\r":
                if !pendingCarriageReturn {
                    updateTransferProgress(from: currentSegment)
                }
                pendingCarriageReturn = true
            case "\n":
                appendOutputLine(ending: "\n")
                currentSegment = ""
                pendingCarriageReturn = false
            default:
                if pendingCarriageReturn {
                    currentSegment = ""
                    pendingCarriageReturn = false
                }
                currentSegment.unicodeScalars.append(scalar)
            }
        }
    }

    mutating func finish() {
        guard !currentSegment.isEmpty else { return }
        appendOutputLine(ending: "")
        currentSegment = ""
        pendingCarriageReturn = false
    }

    mutating func markWorkerFinished(fallbackTotal: Int) {
        hasStartedTransfer = true
        currentFileFraction = 0.0
        let finalTotal = max(totalConsideredFiles ?? 0, totalEntries ?? 0, fallbackTotal)
        totalConsideredFiles = finalTotal
        completedEntries = max(completedEntries, finalTotal)
        completedCheckCount = completedEntries
        progress = 1.0
    }

    static func aggregateParallelProgress(
        parsers: [RsyncProgressParser],
        bucketCounts: [Int]
    ) -> (progress: Double?, scannedFiles: Int, totalFiles: Int, hasStartedTransfer: Bool) {
        let totalFiles = zip(parsers, bucketCounts).reduce(0) { acc, pair in
            acc + max(pair.0.totalConsideredFiles ?? 0, pair.1)
        }
        let scannedFiles = parsers.reduce(0) { acc, parser in
            acc + (parser.scannedFileCount ?? parser.totalConsideredFiles ?? 0)
        }
        let hasStartedTransfer = parsers.contains(where: \.hasStartedTransfer)
        guard hasStartedTransfer else {
            return (nil, scannedFiles, totalFiles, false)
        }
        let completedWork = zip(parsers, bucketCounts).reduce(0.0) { acc, pair in
            let workerTotal = max(pair.0.totalConsideredFiles ?? 0, pair.1)
            let done = min(Double(workerTotal), Double(pair.0.completedCheckCount) + pair.0.currentFileFraction)
            return acc + done
        }
        let fraction = totalFiles > 0 ? min(1.0, completedWork / Double(totalFiles)) : 0.0
        return (fraction, scannedFiles, totalFiles, true)
    }

    static func splitFileListBanner(_ line: String) -> (banner: String, remainder: String)? {
        let leading = line.drop(while: { $0 == " " })
        for kind in [
            "receiving file list ...",
            "building file list ...",
            "sending incremental file list",
            "receiving incremental file list"
        ] where leading.hasPrefix(kind) {
            let rest = leading.dropFirst(kind.count).trimmingCharacters(in: .whitespaces)
            return (kind, rest)
        }
        return nil
    }

    static func combineWorkerOutputs(banner: String?, outputs: [String], summary: String? = nil) -> String {
        let bodies = outputs.compactMap { o -> String? in
            let t = o.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        let mainPart = ((banner.map { [$0] } ?? []) + bodies).joined(separator: "\n")
        if let summary, !summary.isEmpty {
            return mainPart.isEmpty ? summary : "\(mainPart)\n\n\(summary)"
        }
        return mainPart
    }

    static func parseSentReceivedLine(_ trimmed: String) -> (sent: Int64, received: Int64)? {
        guard trimmed.hasPrefix("sent ") else { return nil }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 4,
              let receivedIndex = tokens.firstIndex(of: "received"),
              receivedIndex + 1 < tokens.count,
              let sent = parseByteCount(tokens[1]),
              let received = parseByteCount(tokens[receivedIndex + 1]) else {
            return nil
        }
        return (sent, received)
    }

    static func parseTotalSizeLine(_ trimmed: String) -> Int64? {
        let prefix = "total size is "
        guard trimmed.hasPrefix(prefix) else { return nil }
        let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard let firstToken = rest.split(whereSeparator: \.isWhitespace).first else { return nil }
        return parseByteCount(firstToken)
    }

    static func formatCombinedSummary(
        summaries: [TransferSummary],
        finalizationSummary: TransferSummary? = nil,
        elapsedSeconds: Double
    ) -> String? {
        var sent: Int64 = 0
        var received: Int64 = 0
        var totalSize: Int64 = 0
        var hasSentReceived = false
        var hasTotalSize = false
        for s in summaries {
            sent += s.sentBytes
            received += s.receivedBytes
            totalSize += s.totalSizeBytes
            if s.hasSentReceived { hasSentReceived = true }
            if s.hasTotalSize { hasTotalSize = true }
        }
        if let fin = finalizationSummary {
            sent += fin.sentBytes
            received += fin.receivedBytes
            if fin.hasSentReceived { hasSentReceived = true }
            if fin.hasTotalSize {
                totalSize = fin.totalSizeBytes
                hasTotalSize = true
            }
        }
        guard hasSentReceived || hasTotalSize else { return nil }

        let posix = Locale(identifier: "en_US_POSIX")
        let intFormatter = NumberFormatter()
        intFormatter.locale = posix
        intFormatter.usesGroupingSeparator = true
        intFormatter.groupingSeparator = ","
        intFormatter.maximumFractionDigits = 0

        let decFormatter = NumberFormatter()
        decFormatter.locale = posix
        decFormatter.usesGroupingSeparator = true
        decFormatter.groupingSeparator = ","
        decFormatter.decimalSeparator = "."
        decFormatter.minimumFractionDigits = 2
        decFormatter.maximumFractionDigits = 2

        let intStr: (Int64) -> String = { intFormatter.string(from: NSNumber(value: $0)) ?? "\($0)" }
        let decStr: (Double) -> String = { decFormatter.string(from: NSNumber(value: $0)) ?? String(format: "%.2f", $0) }

        let effectiveElapsed = max(elapsedSeconds, 0.5)
        let totalTransferred = sent + received
        let bytesPerSec = Double(totalTransferred) / effectiveElapsed
        let speedup = totalTransferred > 0 ? Double(totalSize) / Double(totalTransferred) : 0.0

        var lines: [String] = []
        if hasSentReceived {
            lines.append("sent \(intStr(sent)) bytes  received \(intStr(received)) bytes  \(decStr(bytesPerSec)) bytes/sec")
        }
        if hasTotalSize {
            lines.append("total size is \(intStr(totalSize))  speedup is \(decStr(speedup))")
        }
        return lines.joined(separator: "\n")
    }

    static func scanningPhaseText(scannedFiles: Int) -> String {
        scannedFiles > 0 ? "Scanning files (\(scannedFiles.formatted()) found)…" : "Scanning files…"
    }

    private mutating func appendOutputLine(ending: String) {
        guard !updateTransferProgress(from: currentSegment) else { return }

        var segment = currentSegment
        if separatesFileListBanner, let split = Self.splitFileListBanner(segment) {
            if fileListBanner == nil { fileListBanner = split.banner }
            if split.remainder.isEmpty || split.remainder == "done" { return }
            segment = split.remainder
        }

        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        if let scanned = Self.parseGNUScannedFiles(trimmed) {
            recordScannedFiles(scanned, from: trimmed)
            return
        }

        if separatesFileListBanner {
            if let (sent, received) = Self.parseSentReceivedLine(trimmed) {
                transferSummary.sentBytes += sent
                transferSummary.receivedBytes += received
                transferSummary.hasSentReceived = true
                return
            }
            if let totalSize = Self.parseTotalSizeLine(trimmed) {
                transferSummary.totalSizeBytes += totalSize
                transferSummary.hasTotalSize = true
                return
            }
        }

        formattedOutput += segment + ending

        if let total = Self.parseTransferStarting(trimmed) {
            totalEntries = total
            totalConsideredFiles = max(totalConsideredFiles ?? 0, total)
            if total <= 1 {
                progress = 1.0
            } else if progress == nil {
                progress = 0.0
            }
        } else if !trimmed.isEmpty,
                  !trimmed.hasPrefix("sent "),
                  !trimmed.hasPrefix("total size is "),
                  !trimmed.hasPrefix("building file list"),
                  !trimmed.hasPrefix("receiving file list"),
                  trimmed != "sending incremental file list",
                  trimmed != "receiving incremental file list" {
            currentTransferFile = trimmed
        }
    }

    private mutating func recordScannedFiles(_ count: Int, from trimmed: String) {
        scannedFileCount = count
        if trimmed.contains("files to consider") || trimmed.contains("files to check") {
            totalConsideredFiles = max(totalConsideredFiles ?? 0, count)
        }
    }

    @discardableResult
    private mutating func updateTransferProgress(from line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let scanned = Self.parseGNUScannedFiles(trimmed) {
            recordScannedFiles(scanned, from: trimmed)
            return true
        }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 4,
              tokens[0].first?.isNumber == true,
              tokens[1].hasSuffix("%"),
              let percentage = Int(tokens[1].dropLast()),
              (0...100).contains(percentage),
              tokens[2].hasSuffix("B/s"),
              tokens[3].contains(":") else { return false }

        hasStartedTransfer = true
        let parsedBytes = Self.parseByteCount(tokens[0])

        switch mode {
        case .gnuProgress2:
            progress = min(1.0, Double(percentage) / 100.0)
            currentFileFraction = 0.0
            if let parsedBytes {
                completedFileBytes = parsedBytes
                currentFileBytesTransferred = 0
            }
            if let xfr = Self.parseXferCount(from: tokens) {
                completedFileCount = max(completedFileCount, xfr)
            }
            if tokens.count > 4, let counter = tokens.last,
               let (checked, total) = Self.parseCheckCount(counter) {
                totalEntries = total
                totalConsideredFiles = max(totalConsideredFiles ?? 0, total)
                completedEntries = max(completedEntries, min(checked, total))
                completedCheckCount = completedEntries
            }
            return true

        case .openrsync:
            if let parsedBytes {
                currentFileBytesTransferred = parsedBytes
            }
            if tokens.count > 4, let counter = tokens.last,
               let (checked, total) = Self.parseCheckCount(counter) {
                totalEntries = total
                totalConsideredFiles = max(totalConsideredFiles ?? 0, total)
                let denominator = max(1, total - 1)
                completedEntries = max(completedEntries, min(checked, denominator))
                completedCheckCount = max(completedCheckCount, min(checked, total))
                currentFileFraction = 0.0
                progress = min(1.0, Double(completedEntries) / Double(denominator))
                if let xfr = Self.parseXferCount(from: tokens) {
                    if lastRecordedXferCount != xfr {
                        completedFileBytes += currentFileBytesTransferred
                        lastRecordedXferCount = xfr
                    }
                    completedFileCount = max(completedFileCount, xfr)
                } else {
                    completedFileBytes += currentFileBytesTransferred
                    completedFileCount += 1
                }
                currentFileBytesTransferred = 0
            } else {
                let fileFraction = Double(percentage) / 100.0
                currentFileFraction = fileFraction
                if let total = totalEntries, total > 1 {
                    progress = min(1.0, (Double(completedEntries) + fileFraction) / Double(total - 1))
                } else {
                    progress = fileFraction
                }
            }
            return true
        }
    }

    static func decorateArguments(
        _ arguments: String,
        engine: RsyncEngineInfo,
        forParallelWorker: Bool = false
    ) -> String {
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        if !forParallelWorker && engine.supportsInfoProgress2 {
            let hasInfo = tokens.contains { $0.hasPrefix("--info=") || $0 == "--info" }
            let hasProgress = tokens.contains("--progress")
            if hasInfo || hasProgress {
                return trimmed
            }
            return trimmed.isEmpty ? "--info=flist2,progress2" : "\(trimmed) --info=flist2,progress2"
        } else {
            if tokens.contains("--progress") {
                return trimmed
            }
            return trimmed.isEmpty ? "--progress" : "--progress \(trimmed)"
        }
    }

    static func decorateCommand(
        _ command: String,
        arguments: String,
        engine: RsyncEngineInfo,
        forParallelWorker: Bool = false
    ) -> String {
        let prefix = "exec \(engine.path) "
        let quotedPrefix = "exec \(ShellHelper.quote(engine.path)) "
        let matchedPrefix: String
        if command.hasPrefix(prefix) {
            matchedPrefix = prefix
        } else if command.hasPrefix(quotedPrefix) {
            matchedPrefix = quotedPrefix
        } else {
            return command
        }

        let tokens = arguments.split(whereSeparator: \.isWhitespace)
        if !forParallelWorker && engine.supportsInfoProgress2 {
            let hasInfo = tokens.contains { $0.hasPrefix("--info=") || $0 == "--info" }
            let hasProgress = tokens.contains("--progress")
            guard !hasInfo && !hasProgress else { return command }
            // Insert after arguments when possible so -v doesn't suppress progress2.
            if !arguments.isEmpty, let argRange = command.range(of: arguments) {
                var updated = command
                updated.insert(contentsOf: " --info=flist2,progress2", at: argRange.upperBound)
                return updated
            }
            return matchedPrefix + "--info=flist2,progress2 " + command.dropFirst(matchedPrefix.count)
        } else {
            guard !tokens.contains("--progress") else { return command }
            return matchedPrefix + "--progress " + command.dropFirst(matchedPrefix.count)
        }
    }

    private static func parseTransferStarting(_ trimmed: String) -> Int? {
        let prefix = "Transfer starting:"
        guard trimmed.hasPrefix(prefix) else { return nil }
        let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard let firstToken = rest.split(whereSeparator: \.isWhitespace).first else { return nil }
        return Int(firstToken.replacingOccurrences(of: ",", with: ""))
    }

    private static func parseGNUScannedFiles(_ trimmed: String) -> Int? {
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[1].hasPrefix("files") else { return nil }
        let clean = tokens[0].replacingOccurrences(of: ",", with: "")
        guard let count = Int(clean), count >= 0 else { return nil }
        if trimmed.hasSuffix("files...") || trimmed.contains("files to consider") || trimmed.contains("files to check") {
            return count
        }
        return nil
    }

    private static func parseByteCount(_ token: Substring) -> Int64? {
        var clean = token.replacingOccurrences(of: ",", with: "")
        guard !clean.isEmpty else { return nil }
        if clean.hasSuffix("B") {
            clean.removeLast()
            guard !clean.isEmpty else { return nil }
        }
        let multipliers: [(Character, Double)] = [
            ("K", 1_024),
            ("M", 1_024 * 1_024),
            ("G", 1_024 * 1_024 * 1_024),
            ("T", 1_024 * 1_024 * 1_024 * 1_024)
        ]
        if let last = clean.last, let (_, mult) = multipliers.first(where: { $0.0 == Character(last.uppercased()) }) {
            let numStr = String(clean.dropLast())
            guard let value = Double(numStr) else { return nil }
            return Int64((value * mult).rounded())
        }
        return Int64(clean)
    }

    private static func parseXferCount(from tokens: [Substring]) -> Int? {
        for token in tokens {
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "(,)"))
            for prefix in ["xfr#", "xfer#"] {
                if cleaned.hasPrefix(prefix), let count = Int(cleaned.dropFirst(prefix.count)) {
                    return count
                }
            }
        }
        return nil
    }

    private static func parseCheckCount(_ counter: Substring) -> (Int, Int)? {
        let field = counter.split(separator: "=", maxSplits: 1)
        guard field.count == 2, field[1].hasSuffix(")") else { return nil }
        let parts = field[1].dropLast().split(separator: "/")
        guard parts.count == 2,
              let checked = Int(parts[0]),
              let total = Int(parts[1]),
              total > 0, (0...total).contains(checked) else { return nil }
        switch field[0] {
        case "to-check": return (checked, total)
        case "to-chk", "ir-chk": return (total - checked, total)
        default: return nil
        }
    }
}
