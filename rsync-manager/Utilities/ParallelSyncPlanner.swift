import Foundation

struct ParallelTransferFile: Equatable {
    let relativePath: String
    let size: Int64
}

struct ParallelDiscoveryPlan: Equatable {
    let transferFiles: [ParallelTransferFile]
    let directoriesToCreate: [String]
    let needsFinalizationPass: Bool
    let workerSource: String
    let workerDestination: String
}

struct ParallelSyncPlanner {
    static func canUseParallelTransfers(arguments: String) -> Bool {
        let tokens = arguments.split(whereSeparator: \.isWhitespace)
        for token in tokens {
            if token == "--dry-run"
                || token == "--files-from" || token.hasPrefix("--files-from=")
                || token == "--read-batch" || token.hasPrefix("--read-batch=")
                || token == "--write-batch" || token.hasPrefix("--write-batch=")
                || token == "--only-write-batch" || token.hasPrefix("--only-write-batch=") {
                return false
            }
            if isSimpleShortFlags(token) && token.dropFirst().contains("n") {
                return false
            }
        }
        return true
    }

    static func containsDeleteFlag(_ arguments: String) -> Bool {
        arguments.split(whereSeparator: \.isWhitespace).contains { token in
            token == "--delete" || token == "--del" || token.hasPrefix("--delete-")
        }
    }

    static func discoveryArguments(from arguments: String) -> String {
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "-n --out-format='%i %l %n'"
        return trimmed.isEmpty ? prefix : "\(prefix) \(trimmed)"
    }

    static func workerArguments(from arguments: String) -> String {
        let tokens = arguments.split(whereSeparator: \.isWhitespace).filter { token in
            !(token == "--delete" || token == "--del" || token.hasPrefix("--delete-"))
        }
        return tokens.joined(separator: " ")
    }

    static func parseDiscoveryOutput(
        _ output: String,
        source: String,
        destination: String,
        arguments: String
    ) -> ParallelDiscoveryPlan {
        let sourceEndsWithSlash = source.hasSuffix("/")
        let lastComponent = sourceLastComponent(for: source)
        let workerSource: String
        let workerDestination: String

        if sourceEndsWithSlash || lastComponent.isEmpty || lastComponent == "/" {
            workerSource = source
            workerDestination = destination
        } else {
            workerSource = source + "/"
            let strippedDest = stripTrailingSlashes(destination)
            workerDestination = strippedDest.isEmpty ? "\(lastComponent)/" : "\(strippedDest)/\(lastComponent)/"
        }

        var transferFiles: [ParallelTransferFile] = []
        var directoriesToCreate: [String] = []
        var needsFinalizationPass = containsDeleteFlag(arguments)

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty
                || line.hasPrefix("Transfer starting:")
                || line.hasPrefix("sent ")
                || line.hasPrefix("total size is ")
                || line.hasPrefix("building file list")
                || line.hasPrefix("sending incremental")
                || line.hasPrefix("receiving incremental") {
                continue
            }

            if line.hasPrefix("*deleting") {
                needsFinalizationPass = true
                continue
            }

            guard let firstSpace = line.firstIndex(of: " ") else { continue }
            let itemCode = line[..<firstSpace]
            guard itemCode.count >= 2 else { continue }

            let afterItem = line.index(after: firstSpace)
            guard afterItem < line.endIndex,
                  let secondSpace = line[afterItem...].firstIndex(of: " ") else { continue }
            let sizeSlice = line[afterItem..<secondSpace]
            guard let size = Int64(sizeSlice), size >= 0 else { continue }

            let pathStart = line.index(after: secondSpace)
            guard pathStart < line.endIndex else { continue }
            var relPath = String(line[pathStart...])
            if relPath.isEmpty { continue }

            if !sourceEndsWithSlash && !lastComponent.isEmpty {
                if relPath == lastComponent || relPath == lastComponent + "/" {
                    needsFinalizationPass = true
                    continue
                }
                if relPath.hasPrefix(lastComponent + "/") {
                    relPath = String(relPath.dropFirst(lastComponent.count + 1))
                    if relPath.isEmpty { continue }
                }
            }

            let firstChar = itemCode[itemCode.startIndex]
            let secondChar = itemCode[itemCode.index(after: itemCode.startIndex)]

            if (firstChar == ">" || firstChar == "<") && secondChar == "f" {
                transferFiles.append(ParallelTransferFile(relativePath: relPath, size: size))
            } else if firstChar == "c" && secondChar == "d" {
                directoriesToCreate.append(relPath)
                needsFinalizationPass = true
            } else {
                needsFinalizationPass = true
            }
        }

        if !transferFiles.isEmpty && !directoriesToCreate.isEmpty {
            needsFinalizationPass = true
        }

        return ParallelDiscoveryPlan(
            transferFiles: transferFiles,
            directoriesToCreate: directoriesToCreate,
            needsFinalizationPass: needsFinalizationPass,
            workerSource: Self.normalizeRemoteHomePath(workerSource),
            workerDestination: Self.normalizeRemoteHomePath(workerDestination)
        )
    }

    /// Longest Processing Time (LPT) greedy bin-packing balanced by total byte size, then file count.
    static func partitionFiles(_ files: [ParallelTransferFile], workerCount: Int) -> [[ParallelTransferFile]] {
        guard !files.isEmpty else { return [] }
        let k = min(max(workerCount, 1), files.count)
        let sorted = files.sorted {
            if $0.size != $1.size { return $0.size > $1.size }
            return $0.relativePath < $1.relativePath
        }
        var bucketBytes = Array(repeating: Int64(0), count: k)
        var buckets = Array(repeating: [ParallelTransferFile](), count: k)

        for file in sorted {
            var bestIndex = 0
            for i in 1..<k {
                if bucketBytes[i] < bucketBytes[bestIndex]
                    || (bucketBytes[i] == bucketBytes[bestIndex] && buckets[i].count < buckets[bestIndex].count) {
                    bestIndex = i
                }
            }
            buckets[bestIndex].append(file)
            bucketBytes[bestIndex] += file.size
        }

        return buckets.filter { !$0.isEmpty }
    }

    static func filesFromInputData(_ paths: [String]) -> Data {
        guard !paths.isEmpty else { return Data() }
        return Data((paths.joined(separator: "\0") + "\0").utf8)
    }

    /// Strips a leading `~/` on SSH remote endpoints because GNU rsync 3.2.4+ escapes `~` to `\~`
    /// when `--files-from` is enabled, causing the remote server to treat `~` as a literal directory.
    /// Remote `rsync --server` over SSH already starts in the remote user's `$HOME`.
    static func normalizeRemoteHomePath(_ endpoint: String) -> String {
        if endpoint.hasPrefix("/")
            || endpoint.hasPrefix("~")
            || endpoint.hasPrefix(".")
            || endpoint.contains("://")
            || endpoint.contains("::") {
            return endpoint
        }
        guard let colonIndex = endpoint.firstIndex(of: ":") else { return endpoint }
        let hostPart = endpoint[..<colonIndex]
        guard !hostPart.isEmpty && !hostPart.contains("/") else { return endpoint }
        let remotePath = endpoint[endpoint.index(after: colonIndex)...]
        if remotePath == "~" || remotePath == "~/" {
            return "\(hostPart):./"
        }
        if remotePath.hasPrefix("~/") {
            let rest = remotePath.dropFirst(2).drop(while: { $0 == "/" })
            return rest.isEmpty ? "\(hostPart):./" : "\(hostPart):\(rest)"
        }
        return endpoint
    }

    private static func sourceLastComponent(for source: String) -> String {
        let pathPart: String
        if !source.hasPrefix("/"),
           !source.hasPrefix("~"),
           !source.hasPrefix("."),
           let colonIndex = source.firstIndex(of: ":") {
            pathPart = String(source[source.index(after: colonIndex)...])
        } else {
            pathPart = source
        }
        let stripped = stripTrailingSlashes(pathPart)
        if stripped == "/" || stripped == "~" || stripped.isEmpty { return "" }
        return (stripped as NSString).lastPathComponent
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func isSimpleShortFlags<S: StringProtocol>(_ token: S) -> Bool {
        guard token.hasPrefix("-"), !token.hasPrefix("--"), !token.contains("=") else { return false }
        let flags = token.dropFirst()
        return !flags.isEmpty && flags.allSatisfy(\.isLetter) && !flags.contains(where: { "efTMB".contains($0) })
    }
}
