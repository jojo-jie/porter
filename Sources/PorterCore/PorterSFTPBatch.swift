import Foundation

/// OpenSSH `sftp(1)` batch-mode helpers: SFTP subsystem over SSH (same wire protocol as clients like Termius).
public enum PorterSFTPBatch {
    /// Only channel-open failures are safe to retry. A broken connection may
    /// already have performed writes even when no completion marker arrived.
    public static func channelRefused(exitCode: Int32, output: String) -> Bool {
        guard exitCode != 0 else { return false }
        var refused = false
        for line in output.split(separator: "\n") {
            // OpenSSH can transparently reconnect after a mux refusal. The
            // subsequent connection may already have executed the command.
            if line.hasPrefix("Authenticated to ") || line.hasPrefix("sftp> ") {
                refused = false
            } else if line.hasPrefix("mux_client_request_session: session request failed: Session open refused by peer")
                || line.hasPrefix("channel 0: open failed: administratively prohibited:")
                || line.hasPrefix("channel 0: open failed: resource shortage:") {
                refused = true
            }
        }
        return refused
    }

    public struct UploadItem: Sendable {
        public let localAbsolutePath: String
        public let isDirectory: Bool

        public init(localAbsolutePath: String, isDirectory: Bool) {
            self.localAbsolutePath = localAbsolutePath
            self.isDirectory = isDirectory
        }
    }

    /// Produce a `-b` batch token with double-quote rules from the sftp(1) manual.
    public static func batchQuotedPath(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    public static func run(
        host: String,
        batchScript: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        session: PorterSSHTransferSession? = nil
    ) -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        let result = PorterSubprocess.run(
            executable: "/usr/bin/sftp",
            arguments: arguments(host: host, configPath: configPath, session: session),
            stdin: batchScript,
            cancellation: cancellation
        )
        return (result.exitCode, result.output, result.wasCancelled)
    }

    public static func runAsync(
        host: String,
        batchScript: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        session: PorterSSHTransferSession? = nil
    ) async -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        let result = await PorterSubprocess.runAsync(
            executable: "/usr/bin/sftp",
            arguments: arguments(host: host, configPath: configPath, session: session),
            stdin: batchScript,
            cancellation: cancellation
        )
        return (result.exitCode, result.output, result.wasCancelled)
    }

    /// Streams real protocol byte acknowledgements. The debug output is parsed and discarded, not logged.
    public static func runWithProgressAsync(
        host: String,
        batchScript: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        session: PorterSSHTransferSession? = nil,
        currentFile: String? = nil,
        expectedBytes: Int64? = nil,
        onLaunch: (@MainActor @Sendable () -> Void)? = nil,
        onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void
    ) async -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        await runProgressProcess(arguments: ["-vvv"] + arguments(host: host, configPath: configPath, session: session),
            batchScript: batchScript, cancellation: cancellation, currentFile: currentFile,
            expectedBytes: expectedBytes, onLaunch: onLaunch, onProgress: onProgress)
    }

    /// Internal seam for exercising the exact production pipeline against the local sftp-server.
    static func runProgressProcess(
        arguments: [String], batchScript: String, cancellation: PorterSubprocessCancellation?,
        currentFile: String?, expectedBytes: Int64?,
        onLaunch: (@MainActor @Sendable () -> Void)? = nil,
        onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void
    ) async -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        let reporter = SFTPProgressReporter(currentFile: currentFile, expectedBytes: expectedBytes, callback: onProgress)
        let result = await PorterSubprocess.runAsync(
            executable: "/usr/bin/sftp", arguments: arguments, stdin: batchScript, cancellation: cancellation,
            outputLimit: 131_072, onLaunch: onLaunch, onStandardErrorLine: { reporter.consume($0) }
        )
        reporter.finish()
        return (result.exitCode, result.output, result.wasCancelled)
    }

    static func arguments(host: String, configPath: String?, session: PorterSSHTransferSession? = nil) -> [String] {
        (session?.options(host: host, configPath: configPath) ?? []) + SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath) + ["-b", "-", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "--", host]
    }

    public enum ScriptError: Error, LocalizedError {
        case unsupportedPath

        public var errorDescription: String? {
            "SFTP 路径不能包含换行、回车或空字符。"
        }
    }

    private static func validatePath(_ path: String) throws {
        // CRLF forms one Swift Character, but SFTP reads byte-delimited lines.
        guard !path.utf8.contains(where: { $0 == 10 || $0 == 13 || $0 == 0 }) else {
            throw ScriptError.unsupportedPath
        }
    }

    /// After `cd` into `remoteDirectory`, uploads one local filesystem object (file or directory).
    public static func buildUploadScript(remoteDirectory: String, localAbsolutePath: String, isDirectory: Bool) throws -> String {
        try buildMultiUploadScript(
            remoteDirectory: remoteDirectory,
            items: [UploadItem(localAbsolutePath: localAbsolutePath, isDirectory: isDirectory)]
        )
    }

    /// One `cd`, then multiple `put` operations in a single SFTP batch session.
    public static func buildMultiUploadScript(remoteDirectory: String, items: [UploadItem]) throws -> String {
        try validatePath(remoteDirectory)
        for item in items { try validatePath(item.localAbsolutePath) }
        guard !items.isEmpty else { return "" }
        var lines = ["cd \(batchQuotedPath(remoteDirectory))"]
        for item in items {
            let op = item.isDirectory ? "put -pr" : "put -p"
            lines.append("\(op) \(batchQuotedPath(item.localAbsolutePath))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// OpenSSH stops a -b script at the first failing command. A comment echoed
    /// after each item therefore confirms its completion, including zero-byte files.
    /// Suppress command echoes with @, never suppress failures with "-".
    public struct TrackedBatch: Sendable {
        public let script: String
        fileprivate let marker: String
        fileprivate let count: Int

        public func completedCount(exitCode: Int32, output: String) -> Int {
            guard exitCode != 0 else { return count }
            var confirmed = 0
            for line in output.split(separator: "\n") where confirmed < count {
                if line == "\(marker)\(confirmed)" { confirmed += 1 }
            }
            return confirmed
        }

        public func diagnostics(_ output: String) -> String {
            output.split(separator: "\n").filter { !$0.hasPrefix(marker) }.joined(separator: "\n")
        }
    }

    /// Accept only already escaped scripts from buildUploadScript / buildDownloadScript.
    public static func buildTrackedBatch(scripts: [String]) -> TrackedBatch {
        let token = "# porter-\(UUID().uuidString)-"
        var lines = [String]()
        var previousDirectory: Substring?
        for (index, script) in scripts.enumerated() {
            for line in script.split(separator: "\n") {
                // Resolve the shared remote directory only once. Repeating a
                // relative cd would otherwise descend another level per file.
                if line.hasPrefix("cd ") || line.hasPrefix("lcd ") {
                    if previousDirectory == line { continue }
                    previousDirectory = line
                }
                lines.append("@\(line)")
            }
            lines.append("\(token)\(index)")
        }
        return TrackedBatch(script: lines.joined(separator: "\n") + "\n",
                            marker: "sftp> " + token, count: scripts.count)
    }

    /// `lcd` to the destination folder, then `get` one remote path (file or directory tree).
    public static func buildDownloadScript(remotePath: String, localDestinationDirectory: String, remoteIsDirectory: Bool) throws -> String {
        try validatePath(remotePath)
        try validatePath(localDestinationDirectory)
        let getOp = remoteIsDirectory ? "get -rp" : "get -p"
        let lines = [
            "lcd \(batchQuotedPath(localDestinationDirectory))",
            "\(getOp) \(batchQuotedPath(remotePath))",
        ]
        return lines.joined(separator: "\n") + "\n"
    }
}
