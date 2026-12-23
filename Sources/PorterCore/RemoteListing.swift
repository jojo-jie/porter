import Foundation

public enum RemoteListingParseResult: Sendable, Equatable {
    case success(pwd: String, entries: [RemoteListingEntry])
    case invalidFormat
}

public enum RemoteDirectoryListingResult: Sendable, Equatable {
    case success(pwd: String, entries: [RemoteListingEntry])
    case invalidFormat
    case failure(RemoteOperationResult)
}

public struct RemoteListingEntry: Identifiable, Hashable, Sendable {
    public var id: String { name }

    /// Synthetic `..` row for hierarchy navigation.
    public static let parentDirectory = RemoteListingEntry(
        name: "..",
        permissions: "",
        modifiedDisplay: "—",
        sizeDisplay: "—",
        kindLabel: "",
        fileTypeMarker: "",
        isDirectory: true,
        navigable: true,
        sortKey: ""
    )

    public let name: String
    public let permissions: String
    public let modifiedDisplay: String
    public let sizeDisplay: String
    public let kindLabel: String
    public let fileTypeMarker: String
    public let isDirectory: Bool
    public var navigable: Bool
    /// ISO date `yyyy-MM-dd HH:mm` or raw tail for fallback sorting.
    public let sortKey: String
    public let byteSize: UInt64?

    public init(
        name: String,
        permissions: String,
        modifiedDisplay: String,
        sizeDisplay: String,
        kindLabel: String,
        fileTypeMarker: String,
        isDirectory: Bool,
        navigable: Bool,
        sortKey: String,
        byteSize: UInt64? = nil
    ) {
        self.name = name
        self.permissions = permissions
        self.modifiedDisplay = modifiedDisplay
        self.sizeDisplay = sizeDisplay
        self.kindLabel = kindLabel
        self.fileTypeMarker = fileTypeMarker
        self.isDirectory = isDirectory
        self.navigable = navigable
        self.sortKey = sortKey
        self.byteSize = byteSize
    }
}

public enum RemoteDirectoryListingService {
    public static func fetch(
        host: String,
        path: String,
        segmentsSnapshot: [String],
        sortEntries: Bool = true,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath
    ) -> RemoteDirectoryListingResult {
        let script = RemoteListingParser.shellScript(for: path)
        let result = PorterSSH.run(host: host, remoteCommand: script, cancellation: cancellation, configPath: configPath)

        if result.wasCancelled {
            return .failure(RemoteOperationResult(status: .cancelled, message: "目录读取已取消。"))
        }

        if result.exitCode != 0 {
            return .failure(
                RemoteOperationResult(
                    status: .failure(exitCode: result.exitCode),
                    message: RemoteListingParser.humanReadableSSHFailure(
                        exitCode: result.exitCode,
                        output: result.output,
                        attemptedPath: path
                    ),
                    detail: result.output.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                )
            )
        }

        switch RemoteListingParser.parseOutput(result.output, segmentsSnapshot: segmentsSnapshot, sortEntries: sortEntries) {
        case .invalidFormat:
            return .invalidFormat
        case .success(let pwd, let entries):
            return .success(pwd: pwd, entries: entries)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

public enum RemoteListingParser {
    private static let marker = "___PORTER_LS_BEGIN___"
    private static let gnuLongIsoRegex = try? NSRegularExpression(
        pattern: #"^([dl\-])([rwxsSt\-]{9}[+@\.]?)\s+\S+\s+\S+\s+\S+\s+(\d+)\s+(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})\s+(.+)$"#
    )

    public static func shellScript(for path: String) -> String {
        """
        set -e
        \(RemoteShellPath.changeDirectoryCommand(for: path))
        pwd
        printf '%s\\n' '\(marker)'
        LC_ALL=C ls -la --time-style=long-iso 2>/dev/null || LC_ALL=C ls -la
        """
    }

    public static func parseOutput(_ output: String, segmentsSnapshot: [String], sortEntries: Bool = true) -> RemoteListingParseResult {
        let sections = output.components(separatedBy: "\n\(marker)\n")
        guard sections.count == 2 else {
            return .invalidFormat
        }

        let pwd = sections[0].trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed = parseLSLines(sections[1])
        if sortEntries {
            parsed.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }

        if RemotePathCodec.parent(of: segmentsSnapshot) != nil {
            parsed.insert(.parentDirectory, at: 0)
        }

        return .success(pwd: pwd, entries: parsed)
    }

    public static func humanReadableSSHFailure(exitCode: Int32, output: String, attemptedPath: String) -> String {
        let tail = sanitizedRemoteShellOutput(output)
        if tail.isEmpty {
            return "SSH 执行失败（退出码 \(exitCode)）。请确认本机能用同一 Host 别名免交互登录远端，并检查路径「\(attemptedPath)」是否正确。"
        }

        let lines = tail.split(separator: "\n").map(String.init)
        if let line = lines.first(where: { $0.contains("No such file or directory") }) {
            return "无法进入「\(attemptedPath)」：远端路径不存在或拼写有误。\n\(line)"
        }
        if let line = lines.first(where: { $0.contains("Not a directory") }) {
            return "「\(attemptedPath)」不是文件夹，无法作为目录打开。\n\(line)"
        }
        if let line = lines.first(where: { $0.contains("Permission denied") }) {
            return "没有权限进入「\(attemptedPath)」。\n\(line)"
        }

        return "SSH 或远程 shell 出错（退出码 \(exitCode)）：\n\(tail)"
    }

    public static func parseLSLines(_ lines: String) -> [RemoteListingEntry] {
        let byteFormatter = RemoteByteCountFormatting()
        return lines.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine -> RemoteListingEntry? in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if line.hasPrefix("total ") { return nil }

            guard let gnu = gnuLongIsoLine(from: line, byteFormatter: byteFormatter) else {
                return legacyWhitespaceLine(from: line, byteFormatter: byteFormatter)
            }
            return gnu
        }
    }

    private static func gnuLongIsoLine(
        from line: String,
        byteFormatter: RemoteByteCountFormatting
    ) -> RemoteListingEntry? {
        guard let regex = gnuLongIsoRegex,
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let modeR = Range(match.range(at: 1), in: line),
              let permR = Range(match.range(at: 2), in: line),
              let sizeR = Range(match.range(at: 3), in: line),
              let dateR = Range(match.range(at: 4), in: line),
              let timeR = Range(match.range(at: 5), in: line),
              let nameR = Range(match.range(at: 6), in: line)
        else {
            return nil
        }

        let typeChar = String(line[modeR])
        let perm = "\(typeChar)\(String(line[permR]))"
        let size = String(line[sizeR])
        let byteSize = UInt64(size) ?? 0
        let datePart = String(line[dateR])
        let timePart = String(line[timeR])
        let nameField = String(line[nameR]).trimmingCharacters(in: .whitespaces)

        guard !nameField.isEmpty, nameField != ".", nameField != ".." else { return nil }

        let (displayName, isDir, navigable): (String, Bool, Bool) =
            switch typeChar {
            case "d":
                (nameField, true, true)
            case "l":
                navigableSymlink(displayName: nameField)
            default:
                (nameField, false, false)
            }

        let kind: String =
            switch typeChar {
            case "d": "文件夹"
            case "-": "文件"
            case "l": "符号链接"
            default: "其他"
            }

        return RemoteListingEntry(
            name: displayName,
            permissions: perm,
            modifiedDisplay: "\(datePart) \(timePart)",
            sizeDisplay: isDir ? "—" : byteFormatter.string(forBytes: UInt64(size) ?? 0),
            kindLabel: kind,
            fileTypeMarker: typeChar,
            isDirectory: isDir,
            navigable: navigable,
            sortKey: "\(datePart) \(timePart)",
            byteSize: isDir ? nil : byteSize
        )
    }

    private static func navigableSymlink(displayName: String) -> (String, Bool, Bool) {
        let arrow = " -> "
        guard let splitRange = displayName.range(of: arrow) else {
            return (displayName, false, false)
        }
        let linkName = String(displayName[..<splitRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !linkName.isEmpty else { return (displayName, false, false) }
        return (linkName, false, false)
    }

    private static func legacyWhitespaceLine(
        from line: String,
        byteFormatter: RemoteByteCountFormatting
    ) -> RemoteListingEntry? {
        let pieces = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard pieces.count >= 9 else { return nil }
        let mode = pieces[0]
        guard let typeChar = mode.first, "dl-".contains(typeChar) else { return nil }

        let name = pieces.dropFirst(8).joined(separator: " ")
        guard !name.isEmpty, name != ".", name != ".." else { return nil }

        let isDir = typeChar == "d"
        let month = pieces[5]
        let day = pieces[6]
        let timeOrYear = pieces[7]
        let modified = "\(month) \(day) \(timeOrYear)"
        let size = pieces[4]
        let byteSize = UInt64(size) ?? 0

        return RemoteListingEntry(
            name: name,
            permissions: mode,
            modifiedDisplay: modified,
            sizeDisplay: isDir ? "—" : byteFormatter.string(forBytes: UInt64(size) ?? 0),
            kindLabel: isDir ? "文件夹" : (typeChar == "l" ? "符号链接" : "文件"),
            fileTypeMarker: String(typeChar),
            isDirectory: isDir,
            navigable: isDir,
            sortKey: modified,
            byteSize: isDir ? nil : byteSize
        )
    }

    private static func sanitizedRemoteShellOutput(_ output: String) -> String {
        output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "___PORTER_ERR_CD" }
            .joined(separator: "\n")
    }
}

private final class RemoteByteCountFormatting {
    private let formatter: Foundation.ByteCountFormatter

    init() {
        formatter = Foundation.ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
    }

    func string(forBytes bytes: UInt64) -> String {
        formatter.string(fromByteCount: Int64(bytes))
    }
}
