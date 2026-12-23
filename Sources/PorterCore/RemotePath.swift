import Foundation

public enum RemoteShellPath {
    public static func changeDirectoryCommand(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.isEmpty ? "~" : trimmed
        if normalized == "~" || normalized == "~/" {
            return "cd \"$HOME\""
        }
        if normalized.hasPrefix("~/") {
            let tail = String(normalized.dropFirst(2))
            return "cd \"$HOME\"/\(remoteSingleQuoted(tail))"
        }
        if normalized.hasPrefix("-") {
            return "cd ./\(remoteSingleQuoted(normalized))"
        }
        return "cd \(remoteSingleQuoted(normalized))"
    }

    /// POSIX `sh` snippet: rename/move with safely quoted full paths (`mv -- src dst`).
    ///
    /// Paths are single-quoted per ``remoteSingleQuoted(_:)`` (no unescaped user interpolation). For cross-host safety,
    /// validate basename segments with ``RemoteFileNameValidation`` before building paths.
    public static func moveItemShellCommand(from oldPath: String, to newPath: String) -> String {
        "mv -- \(remotePathShellArgument(for: oldPath)) \(remotePathShellArgument(for: newPath))"
    }

    /// POSIX `sh` snippet: remove a file/symlink (`rm -f`) or directory tree (`rm -rf`), with safely quoted path.
    public static func removeItemShellCommand(path: String, recursive: Bool) -> String {
        if recursive {
            return "rm -rf -- \(remotePathShellArgument(for: path))"
        }
        return "rm -f -- \(remotePathShellArgument(for: path))"
    }

    /// Create a directory without silently accepting an existing path.
    public static func createDirectoryShellCommand(path: String) -> String {
        let target = remotePathShellArgument(for: path)
        return """
        if \(itemExistsTestLine(for: path)); then exit 2; fi
        mkdir -- \(target)
        """
    }

    /// Create an empty file with shell noclobber so a concurrent creator is never overwritten.
    public static func createEmptyFileShellCommand(path: String) -> String {
        let target = remotePathShellArgument(for: path)
        return """
        if \(itemExistsTestLine(for: path)); then exit 2; fi
        (set -C; : > \(target))
        """
    }

    public static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    static func remoteSingleQuoted(_ value: String) -> String {
        shellSingleQuoted(value)
    }
}

/// Local shell command to start an interactive remote shell after a safe ``RemoteShellPath`` `cd`.
///
/// The remote side runs `bash -lc "$(printf %s … | base64 -d)"` so the payload can contain single quotes from
/// ``RemoteShellPath/changeDirectoryCommand(for:)`` without nested quoting issues. Using a pipe into `bash` stdin
/// causes `exec bash` to exit immediately when SSH closes the pipe. Requires `base64` and `bash` on the server.
public enum PorterSSHInteractiveCommand {
    public static func localShellInvocation(
        hostAlias: String,
        remotePath: String,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath
    ) -> String {
        let configArguments = SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath)
            .map(posixSingleQuoted).joined(separator: " ")
        let prefix = configArguments.isEmpty ? "ssh -t" : "ssh -t \(configArguments)"
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cdLine = RemoteShellPath.changeDirectoryCommand(for: trimmed)
        let innerShell = cdLine + " && exec bash -i"
        guard let data = innerShell.data(using: .utf8) else {
            return "\(prefix) -- \(posixSingleQuoted(hostAlias))"
        }
        let encoded = data.base64EncodedString()
        let remoteCommand = "bash -lc \"$(printf %s \(posixSingleQuoted(encoded)) | base64 -d)\""
        return "\(prefix) -- \(posixSingleQuoted(hostAlias)) \(posixSingleQuoted(remoteCommand))"
    }

    private static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public enum RemotePathCodec {
    public static func split(_ raw: String) -> [String] {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return ["~"] }
        if t == "/" { return ["/"] }
        if t == "~" || t == "~/" { return ["~"] }
        if t.hasPrefix("~/") {
            let tail = String(t.dropFirst(2))
            let body = tail.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            return ["~"] + body
        }
        if t.hasPrefix("/") {
            let tail = String(t.dropFirst())
            let body = tail.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            return ["/"] + body
        }
        let body = t.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        return body.isEmpty ? ["~"] : body
    }

    public static func join(_ segments: [String]) -> String {
        guard let first = segments.first else { return "~" }
        if first == "~" {
            if segments.count == 1 { return "~" }
            return "~/" + segments.dropFirst().joined(separator: "/")
        }
        if first == "/" {
            if segments.count == 1 { return "/" }
            return "/" + segments.dropFirst().joined(separator: "/")
        }
        return segments.joined(separator: "/")
    }

    /// Parent breadcrumb segments, or nil if already at filesystem root-ish stop.
    public static func parent(of segments: [String]) -> [String]? {
        guard segments.count > 1 else { return nil }
        return Array(segments.dropLast())
    }

    /// Append a path component produced by listing (already unescaped plain name).
    public static func appendComponent(_ segments: [String], _ name: String) -> [String] {
        var next = segments
        next.append(name)
        return next
    }

    /// Resolves a typed path against the current browser location.
    ///
    /// Absolute paths and home-relative paths replace the current location; other inputs are treated as
    /// descendants of `base`. Dot segments are normalized so `foo/../bar` behaves like a shell `cd`.
    public static func resolve(_ raw: String, against base: [String]) -> [String] {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return base }
        if t == "/" || t == "~" || t == "~/" || t.hasPrefix("/") || t.hasPrefix("~/") {
            return split(t)
        }

        var resolved = base.isEmpty ? ["~"] : base
        for part in t.split(separator: "/").map(String.init).filter({ !$0.isEmpty }) {
            if part == "." { continue }
            if part == ".." {
                if let parent = parent(of: resolved) {
                    resolved = parent
                }
                continue
            }
            resolved.append(part)
        }
        return resolved
    }

    /// Remote path after uploading `name` into `directory` (e.g. `~/uploads` + `readme.txt`).
    public static func childPath(in directory: String, name: String) -> String {
        join(appendComponent(split(directory), name))
    }
}

extension RemoteShellPath {
    /// Shell argument for a remote path, with the same `~` / quoting rules as ``changeDirectoryCommand(for:)``.
    public static func remotePathShellArgument(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return literalPathArgument(trimmed.isEmpty ? "~" : trimmed)
    }

    private static func literalPathArgument(_ normalized: String) -> String {
        if normalized == "~" || normalized == "~/" {
            return "\"$HOME\""
        }
        if normalized.hasPrefix("~/") {
            let tail = String(normalized.dropFirst(2))
            return "\"$HOME\"/\(remoteSingleQuoted(tail))"
        }
        if normalized.hasPrefix("-") {
            return "./\(remoteSingleQuoted(normalized))"
        }
        return remoteSingleQuoted(normalized)
    }

    /// POSIX existence check (including dangling symlinks), with the same `~` / quoting rules as ``changeDirectoryCommand(for:)``.
    public static func itemExistsTestLine(for path: String) -> String {
        let target = remotePathShellArgument(for: path)
        // POSIX test has no -- delimiter; -L also detects dangling symlinks.
        return "test -e \(target) || test -L \(target)"
    }

    /// One remote shell script that probes many paths; prints `PORTER_EXISTS <index> <0|1>` per line.
    public static func batchItemExistenceProbeScript(paths: [String]) -> String {
        guard !paths.isEmpty else { return "true" }
        var lines = ["set +e"]
        for (index, path) in paths.enumerated() {
            lines.append(
                "if \(itemExistsTestLine(for: path)); then echo \"PORTER_EXISTS \(index) 1\"; else echo \"PORTER_EXISTS \(index) 0\"; fi"
            )
        }
        return lines.joined(separator: "\n")
    }

    /// Keep each remote command below the per-argument limit, including shell escaping.
    /// A loop sends each path just once. Indices start at zero in each chunk.
    public static func existenceProbes(paths: [String]) -> [(command: String, count: Int)] {
        let prefix = "set +e\ni=0\nfor p in"
        let suffix = """

        do
          if test -e "$p" || test -L "$p"; then v=1; else v=0; fi
          echo "PORTER_EXISTS $i $v"
          i=$((i+1))
        done
        """
        let budget = 64 * 1024 - suffix.utf8.count
        var batches: [(String, Int)] = []
        var command = prefix
        var count = 0
        for path in paths {
            // The directory has been normalized already. A trailing space in
            // the local filename must be preserved during conflict checks.
            let argument = " " + literalPathArgument(path)
            if count > 0 && command.utf8.count + argument.utf8.count > budget {
                batches.append((command + suffix, count))
                command = prefix
                count = 0
            }
            command += argument
            count += 1
        }
        if count > 0 { batches.append((command + suffix, count)) }
        return batches
    }

    /// Parses ``batchItemExistenceProbeScript(paths:)`` output; `nil` entries were not reported.
    public static func parseBatchExistenceProbeOutput(_ output: String, count: Int) -> [Bool?] {
        guard count > 0 else { return [] }
        var results = [Bool?](repeating: nil, count: count)
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 3,
                  parts[0] == "PORTER_EXISTS",
                  let index = Int(parts[1]),
                  index >= 0, index < count
            else {
                continue
            }
            switch parts[2] {
            case "0":
                results[index] = false
            case "1":
                results[index] = true
            default:
                break
            }
        }
        return results
    }
}
