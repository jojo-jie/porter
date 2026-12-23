import Foundation
import PorterCore

struct UploadProgressUpdate: Sendable {
    enum Phase: Sendable { case preparing, uploading }
    let phase: Phase
    let completedCount: Int
    let totalCount: Int
    let detail: String?
    var engineLabel: String? = nil
    var fallbackReason: String? = nil
    var currentFile: String? = nil
    var transferredBytes: Int64? = nil
    var totalBytes: Int64? = nil
    var bytesPerSecond: Double? = nil
    var estimatedTimeRemaining: TimeInterval? = nil
}

enum Uploader {
    struct Outcome: Sendable {
        let result: RemoteOperationResult
        let failedFileURLs: [URL]
        let summary: UploadSummary?
        var message: String { result.message }
        var wasCancelled: Bool { result.wasCancelled }

        init(status: RemoteOperationResult.Status, message: String, detail: String? = nil, failedFileURLs: [URL] = [], summary: UploadSummary? = nil) {
            self.summary = summary
            self.result = RemoteOperationResult(status: status, message: message, detail: detail)
            self.failedFileURLs = failedFileURLs
        }
    }

    struct ConflictCheck: Sendable {
        let conflictingNames: [String]
        let result: RemoteOperationResult
        var existingRemoteNames: [String] = []

        func skipIndices(for names: [String]) -> IndexSet {
            var planned = Set(existingRemoteNames.map(TransferName.key))
            return IndexSet(names.indices.filter { !planned.insert(TransferName.key(names[$0])).inserted })
        }
    }

    struct TransferRequest: Sendable {
        let host: String
        let script: String
        let cancellation: PorterSubprocessCancellation?
        let configPath: String?
        let name: String
        let expectedBytes: Int64?
        var session: PorterSSHTransferSession? = nil
    }

    struct TransferResult: Sendable {
        let exitCode: Int32
        let output: String
        let wasCancelled: Bool
    }

    typealias TransferRunner = @Sendable (TransferRequest, @escaping @Sendable (SFTPTransferProgress) -> Void) async -> TransferResult

    private struct Candidate: Sendable {
        let url: URL
        let script: String
        let size: Int64?
        let isDirectory: Bool
        var canUseRust: Bool { !isDirectory && (size ?? 0) > 0 }
        var canBatch: Bool { !isDirectory && size.map { $0 <= 256 * 1024 } == true }
        var name: String { url.lastPathComponent }
    }

    /// Read-only existence probe used before presenting an overwrite confirmation.
    static func preflightConflicts(
        fileURLs: [URL], host: String, remotePath: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath
    ) async -> ConflictCheck {
        let urls = uniqueFileURLs(fileURLs)
        guard !urls.isEmpty else {
            return ConflictCheck(conflictingNames: [], result: RemoteOperationResult(status: .success, message: "没有可上传的本地文件。"))
        }
        let paths = urls.map { RemotePathCodec.childPath(in: remotePath, name: $0.lastPathComponent) }
        var exists: [Bool?] = []
        for probe in RemoteShellPath.existenceProbes(paths: paths) {
            guard probe.command.utf8.count <= 65_536 else {
                return ConflictCheck(conflictingNames: [], result: RemoteOperationResult(
                    status: .failure(exitCode: nil), message: "远端路径过长，无法检查同名项目。"))
            }
            let result = await PorterSSH.runAsync(host: host, remoteCommand: probe.command,
                cancellation: cancellation, configPath: configPath)
            if result.wasCancelled || Task.isCancelled {
                return ConflictCheck(conflictingNames: [], result: RemoteOperationResult(status: .cancelled, message: "上传检查已取消。"))
            }
            guard result.exitCode == 0 else {
                return ConflictCheck(conflictingNames: [], result: .subprocessFailure(prefix: "无法检查上传目标", exitCode: result.exitCode, output: result.output))
            }
            let chunk = RemoteShellPath.parseBatchExistenceProbeOutput(result.output, count: probe.count)
            exists.append(contentsOf: chunk)
            if chunk.contains(nil) { break }
        }
        return resolveConflicts(fileURLs: urls, existence: exists)
    }

    static func resolveConflicts(fileURLs urls: [URL], existence exists: [Bool?]) -> ConflictCheck {
        guard exists.count == urls.count, !exists.contains(where: { $0 == nil }) else {
            return ConflictCheck(conflictingNames: [], result: RemoteOperationResult(status: .failure(exitCode: nil), message: "无法确认远端同名项目，上传已停止。"))
        }
        var seen = Set<String>()
        var conflicts = Set<String>()
        var remoteNames = Set<String>()
        for (index, url) in urls.enumerated() {
            let name = url.lastPathComponent
            if exists[index] == true { remoteNames.insert(name) }
            let duplicate = !seen.insert(TransferName.key(name)).inserted
            if exists[index] == true || duplicate { conflicts.insert(name) }
        }
        return ConflictCheck(conflictingNames: conflicts.sorted(), result: RemoteOperationResult(status: .success, message: "上传目标检查完成。"), existingRemoteNames: remoteNames.sorted())
    }

    static func upload(
        fileURLs: [URL], host: String, remotePath: String,
        conflictStrategy: UploadConflictStrategy,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        onProgress: (@Sendable (UploadProgressUpdate) -> Void)? = nil,
        rust: RustTransfer.Configuration? = .forUpload(),
        transfer: TransferRunner? = nil, batchSize: Int? = nil, parallelism: Int? = nil
    ) async -> Outcome {
        let urls = uniqueFileURLs(fileURLs)
        var failed: [URL] = []
        var details: [String] = []
        var candidates: [Candidate] = []
        onProgress?(UploadProgressUpdate(phase: .preparing, completedCount: 0, totalCount: urls.count, detail: "正在检查本地项目…"))
        for url in urls {
            if Task.isCancelled || cancellation?.isCancelled == true {
                return Outcome(status: .cancelled, message: "上传已取消。", failedFileURLs: urls)
            }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
                  FileManager.default.isReadableFile(atPath: url.path) else {
                failed.append(url)
                details.append("无法读取本地项目：\(url.lastPathComponent)")
                continue
            }
            do {
                let script = try PorterSFTPBatch.buildUploadScript(remoteDirectory: remotePath, localAbsolutePath: url.path, isDirectory: directory.boolValue)
                candidates.append(Candidate(url: url, script: script, size: localByteCount(url), isDirectory: directory.boolValue))
            } catch {
                failed.append(url)
                details.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }

        var skipped: [String] = []
        if conflictStrategy == .skip, !candidates.isEmpty {
            let check = await preflightConflicts(fileURLs: candidates.map(\.url), host: host, remotePath: remotePath,
                cancellation: cancellation, configPath: configPath)
            guard check.result.succeeded else {
                return Outcome(status: check.result.status, message: check.result.message, failedFileURLs: urls)
            }
            let skip = check.skipIndices(for: candidates.map(\.name))
            candidates = candidates.enumerated().compactMap { index, candidate in
                if skip.contains(index) {
                    skipped.append(candidate.name)
                    return nil
                }
                return candidate
            }
        }

        let fallback = rust != nil && parallelism == 1 ? "已确认覆盖，按顺序上传"
            : (rust == nil ? RustTransfer.unavailableReason : nil)
        let preparedCandidates = candidates
        let initialFailed = failed
        let initialDetails = details
        let skippedNames = skipped
        return await PorterSSHTransferSession.withSession(enabled: transfer == nil && !candidates.isEmpty,
            host: host, configPath: configPath, cancellation: cancellation) { session in
            await transferCandidates(preparedCandidates, failed: initialFailed, details: initialDetails, skipped: skippedNames,
                host: host, remotePath: remotePath,
                rust: transfer == nil && parallelism != 1 ? rust : nil, fallback: fallback,
                batchSize: max(1, min(64, batchSize ?? (transfer == nil ? 64 : 1))),
                parallel: parallelism.map { $0 >= 2 } ?? (session != nil),
                cancellation: cancellation, configPath: configPath, onProgress: onProgress, transfer: transfer, session: session)
        }
    }

    private struct Attempt: Sendable {
        let range: Range<Int>
        let confirmed: Int
        let cancelled: Bool
        let refused: Bool
        let diagnostic: String
    }

    private static func transferCandidates(
        _ candidates: [Candidate], failed initialFailed: [URL], details initialDetails: [String], skipped: [String],
        host: String, remotePath: String, rust: RustTransfer.Configuration?, fallback: String?,
        batchSize: Int, parallel: Bool, cancellation: PorterSubprocessCancellation?, configPath: String?,
        onProgress: (@Sendable (UploadProgressUpdate) -> Void)?, transfer: TransferRunner?, session: PorterSSHTransferSession?
    ) async -> Outcome {
        // Overwrites of the same basename must keep selection order, even on case-insensitive servers.
        let names = candidates.map { TransferName.key($0.name) }
        let distinct = Set(names).count == candidates.count
        var dual = parallel && candidates.count > 1 && distinct
        let execute = transfer ?? performTransfer
        let progress = UploadProgressStore(count: candidates.count, total: sumKnown(candidates.map(\.size)), report: onProgress)
        var succeeded = IndexSet()
        var errors: [Int: String] = [:]
        var stopped = false
        var rustEnabled = rust != nil && distinct
        var warnings = [String]()
        let defaultReason = rust != nil && !distinct ? "存在同名项目，按顺序上传" : fallback

        func attempt(_ range: Range<Int>, lane: Int) async -> Attempt {
            let group = candidates[range]
            let candidate = candidates[range.lowerBound]
            let batch = group.count > 1 ? PorterSFTPBatch.buildTrackedBatch(scripts: group.map(\.script)) : nil
            let expectedBytes = sumKnown(group.map(\.size))
            let request = TransferRequest(host: host, script: batch?.script ?? candidate.script,
                cancellation: cancellation, configPath: configPath, name: candidate.name,
                expectedBytes: expectedBytes, session: session)
            let reason: String?
            if let defaultReason { reason = defaultReason }
            else if rust == nil { reason = nil }
            else if let refusal = progress.refusal { reason = refusal }
            else if candidate.isDirectory { reason = "目录使用 OpenSSH" }
            else if candidate.size == 0 { reason = "空文件上传使用 OpenSSH" }
            else if candidate.size == nil { reason = "无法确定文件大小或类型" }
            else { reason = "当前批次使用 OpenSSH" }
            progress.start(lane, file: candidate.name, engine: "OpenSSH", reason: reason)
            let result = await execute(request) { progress.update(lane, $0) }
            let confirmed = batch?.completedCount(exitCode: result.wasCancelled ? 130 : result.exitCode, output: result.output)
                ?? (result.exitCode == 0 && !result.wasCancelled ? 1 : 0)
            let refused = confirmed == 0 && !result.wasCancelled && !progress.hasBytes(lane)
                && PorterSFTPBatch.channelRefused(exitCode: result.exitCode, output: result.output)
            return Attempt(range: range, confirmed: confirmed, cancelled: result.wasCancelled, refused: refused,
                           diagnostic: batch?.diagnostics(result.output) ?? result.output)
        }

        var cursor = 0
        while cursor < candidates.count && !stopped {
            if Task.isCancelled || cancellation?.isCancelled == true { stopped = true; break }
            // Bound each wave. Directory and unknown-size items form serial barriers.
            let start = cursor
            let head = candidates[start]
            // Rust owns one SFTP channel and multiplexes file requests within it.
            // An explicit overwrite (serial), directory, or empty file stays on OpenSSH.
            if rustEnabled, let rust, head.canUseRust {
                let group = candidates[start...].prefix(128).prefix { $0.canUseRust }
                let items = group.compactMap { candidate -> RustTransfer.Item? in
                    guard let size = candidate.size else { return nil }
                    return RustTransfer.Item(local: candidate.url.path,
                        remote: RemotePathCodec.childPath(in: remotePath, name: candidate.name), size: size)
                }
                let label = "Rust · 最多 \(rust.concurrency) 路"
                progress.start(0, file: head.name, engine: label, reason: nil)
                if let results = await RustTransfer.run(items: items, upload: true, concurrency: rust.concurrency,
                    host: host, configPath: configPath, session: session, cancellation: cancellation,
                    onFallback: { progress.refuseRust($0) },
                    onProgress: { progress.update(0, $0) }, helperURL: rust.helper) {
                    progress.confirmEngine(label)
                    for (index, result) in zip(group.indices, results) {
                        if result.succeeded {
                            succeeded.insert(index)
                            if let detail = result.detail { warnings.append(detail) }
                        } else if result.wasCancelled {
                            stopped = true
                        } else {
                            errors[index] = result.detail ?? result.message
                        }
                    }
                    stopped = stopped || Task.isCancelled || cancellation?.isCancelled == true
                    progress.finish(0, completed: results.filter { !$0.wasCancelled }.count, needsBytes: true)
                    cursor += group.count
                    continue
                }
                rustEnabled = false
                if Task.isCancelled || cancellation?.isCancelled == true { stopped = true; break }
            }
            let emptyUpload = rustEnabled && head.size == 0
            let pair = dual && !head.isDirectory && head.size != nil && !emptyUpload
            let run = head.canBatch && !emptyUpload
                ? candidates[start...].prefix(batchSize * (pair ? 2 : 1)).prefix(while: { $0.canBatch }).count
                : 1
            cursor += run
            var ranges = [start..<cursor]
            if pair && run > 1 {
                let mid = start + (run + 1) / 2
                ranges = [start..<mid, mid..<cursor]
            } else if pair && cursor < candidates.count && !(rustEnabled && candidates[cursor].canUseRust)
                        && !candidates[cursor].isDirectory && candidates[cursor].size != nil {
                ranges.append(cursor..<(cursor + 1))
                cursor += 1
            }
            // Wait for both lanes before retrying a refused channel. Only unattempted
            // suffixes are queued after a normal batch failure.
            while !ranges.isEmpty && !stopped {
                if Task.isCancelled || cancellation?.isCancelled == true { stopped = true; break }
                let attempts: [Attempt]
                if ranges.count == 2 && dual {
                    let left = ranges[0], right = ranges[1]
                    async let a = attempt(left, lane: 0)
                    async let b = attempt(right, lane: 1)
                    attempts = await [a, b]
                    ranges.removeAll()
                } else {
                    attempts = [await attempt(ranges.removeFirst(), lane: 0)]
                }
                for (lane, result) in attempts.enumerated() {
                    let first = result.range.lowerBound
                    var next = first + result.confirmed
                    succeeded.insert(integersIn: first..<next)
                    stopped = stopped || result.cancelled
                    let deferRefused = result.refused && attempts.count == 2
                    if deferRefused {
                        dual = false
                    } else if !result.cancelled && next < result.range.upperBound {
                        errors[next] = result.diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
                        next += 1
                    }
                    progress.finish(lane, completed: next - first,
                                    needsBytes: !deferRefused && candidates[result.range].contains { $0.size != 0 })
                    if next < result.range.upperBound { ranges.append(next..<result.range.upperBound) }
                }
            }
        }
        let uploaded = succeeded.map { candidates[$0].name }
        let failed = initialFailed + candidates.indices.filter { !succeeded.contains($0) }.map { candidates[$0].url }
        let details = initialDetails + errors.keys.sorted().map { "\(candidates[$0].name)：\(errors[$0] ?? "")" }
        let failures = stopped ? initialFailed.count + errors.count : failed.count
        let totals = UploadSummary(succeeded: succeeded.count, skipped: skipped.count, failed: failures,
            unfinished: max(0, failed.count - failures), cancelled: stopped, warnings: warnings,
            metrics: progress.metrics(bytes: sumKnown(succeeded.map { candidates[$0].size })))
        return Outcome(status: stopped ? .cancelled : (failed.isEmpty ? .success : .failure(exitCode: nil)),
            message: ([summary(uploaded: uploaded, skipped: skipped, failed: failed, cancelled: stopped)] + warnings).joined(separator: "\n"),
            detail: details.isEmpty ? nil : details.joined(separator: "\n"), failedFileURLs: failed, summary: totals)
    }

    private static func performTransfer(_ request: TransferRequest, onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void) async -> TransferResult {
        let result = await PorterSFTPBatch.runWithProgressAsync(host: request.host, batchScript: request.script,
            cancellation: request.cancellation, configPath: request.configPath, session: request.session, currentFile: request.name,
            expectedBytes: request.expectedBytes, onProgress: onProgress)
        return TransferResult(exitCode: result.exitCode, output: result.output, wasCancelled: result.wasCancelled)
    }

    private static func uniqueFileURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return urls.filter { $0.isFileURL && seen.insert($0.standardizedFileURL).inserted }
    }

    /// Unknown or skipped filesystem objects make the total unknown, rather than an inaccurate percentage.
    static func localByteCount(_ url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return nil }
        if values.isRegularFile == true { return values.fileSize.map(Int64.init) }
        guard values.isDirectory == true else { return nil }
        var enumerationFailed = false
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
            enumerationFailed = true
            return false
        }) else { return nil }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard !Task.isCancelled, let childValues = try? child.resourceValues(forKeys: keys), childValues.isSymbolicLink != true else { return nil }
            if childValues.isDirectory == true { continue }
            guard childValues.isRegularFile == true, let size = childValues.fileSize else { return nil }
            let next = total.addingReportingOverflow(Int64(size))
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        return enumerationFailed ? nil : total
    }

    private static func sumKnown(_ sizes: [Int64?]) -> Int64? {
        var total: Int64 = 0
        for size in sizes {
            guard let size else { return nil }
            let next = total.addingReportingOverflow(size)
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        return total
    }

    private static func summary(uploaded: [String], skipped: [String], failed: [URL], cancelled: Bool) -> String {
        var lines: [String] = []
        if cancelled { lines.append("上传已取消。") }
        if !uploaded.isEmpty { lines.append("上传完成（SFTP）：\(uploaded.joined(separator: ", "))") }
        if !skipped.isEmpty { lines.append("已跳过（同名目标）：\(skipped.joined(separator: ", "))") }
        if !failed.isEmpty { lines.append("\(cancelled ? "未完成" : "上传失败")：\(failed.map(\.lastPathComponent).joined(separator: ", "))") }
        return lines.isEmpty ? "没有可上传的本地文件。" : lines.joined(separator: "\n")
    }
}

// Both stderr readers deliver callbacks concurrently. Serialize emission with updates
// so a later snapshot can never be followed by an earlier byte count.
private final class UploadProgressStore: @unchecked Sendable {
    private let lock = NSLock()
    private let started = ProcessInfo.processInfo.systemUptime
    private let count: Int
    private let report: (@Sendable (UploadProgressUpdate) -> Void)?
    private var total: Int64?
    private var completed = 0
    private var bytes: Int64 = 0
    private var laneBytes: [Int64] = [0, 0]
    private var files = ["", ""]
    private var currentEngine = ""
    private var currentReason: String?
    private var engines = [String]()
    private var reasons = [String]()
    private var rustRefusal: String?

    var refusal: String? { lock.withLock { rustRefusal } }

    func refuseRust(_ reason: String) {
        lock.withLock { rustRefusal = reason }
    }

    func confirmEngine(_ engine: String) {
        lock.withLock {
            if !engines.contains(engine) { engines.append(engine) }
        }
    }

    func metrics(bytes: Int64?) -> TransferMetrics? {
        lock.withLock {
            guard !engines.isEmpty else { return nil }
            return TransferMetrics(engineLabel: engines.joined(separator: " + "),
                fallbackReason: reasons.isEmpty ? nil : reasons.joined(separator: "、"),
                duration: ProcessInfo.processInfo.systemUptime - started, bytes: bytes)
        }
    }

    init(count: Int, total: Int64?, report: (@Sendable (UploadProgressUpdate) -> Void)?) {
        self.count = count
        self.total = total
        self.report = report
    }

    func start(_ lane: Int, file: String, engine: String, reason: String?) {
        lock.withLock {
            currentEngine = engine
            currentReason = reason
            if engine == "OpenSSH", !engines.contains(engine) { engines.append(engine) }
            if let reason, !reasons.contains(reason) { reasons.append(reason) }
            files[lane] = file
            laneBytes[lane] = 0
            emit(lane, observed: false)
        }
    }

    func hasBytes(_ lane: Int) -> Bool { lock.withLock { laneBytes[lane] > 0 } }

    func update(_ lane: Int, _ progress: SFTPTransferProgress) {
        lock.withLock {
            if let file = progress.currentFile { files[lane] = file }
            bytes += progress.transferredBytes - laneBytes[lane]
            laneBytes[lane] = progress.transferredBytes
            emit(lane, observed: progress.hasByteProgress)
        }
    }

    func finish(_ lane: Int, completed items: Int, needsBytes: Bool) {
        lock.withLock {
            completed += items
            if needsBytes && laneBytes[lane] == 0 { total = nil }
            emit(lane, observed: true)
        }
    }

    private func emit(_ lane: Int, observed: Bool) {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let speed = elapsed >= 0.25 && bytes > 0 ? Double(bytes) / elapsed : nil
        let known = observed ? total.flatMap { $0 >= bytes ? $0 : nil } : nil
        let eta = known.flatMap { size in speed.map { Double(size - bytes) / $0 } }
        report?(UploadProgressUpdate(phase: .uploading, completedCount: completed, totalCount: count,
            detail: files[lane], engineLabel: currentEngine, fallbackReason: currentReason, currentFile: files[lane], transferredBytes: bytes,
            totalBytes: known, bytesPerSecond: speed, estimatedTimeRemaining: eta))
    }
}
