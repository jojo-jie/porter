import Foundation
import PorterCore

struct DownloadRoute: Sendable, Equatable {
    let engine: String
    let reason: String?

    static func openSSH(for item: BrowserDownloadRequest, requestedRust: Bool, unavailable: String?) -> Self {
        let reason: String?
        if !requestedRust { reason = unavailable }
        else if item.entry.isDirectory { reason = "目录下载使用 OpenSSH" }
        else if item.entry.fileTypeMarker != "-" { reason = "非普通文件使用 OpenSSH" }
        else if item.entry.byteSize == nil { reason = "文件大小未知" }
        else { reason = "当前路径或目标不适用 Rust" }
        return Self(engine: "OpenSSH", reason: reason)
    }

    func metrics(_ completed: [(Int, RemoteOperationResult)], requests: [BrowserDownloadRequest],
                 duration: TimeInterval) -> TransferMetrics {
        var bytes: Int64? = 0
        for (index, result) in completed where result.succeeded {
            let entry = requests[index].entry
            guard !entry.isDirectory, entry.fileTypeMarker == "-", let size = entry.byteSize,
                  let sum = bytes, size <= UInt64(Int64.max - sum) else { bytes = nil; break }
            bytes = sum + Int64(size)
        }
        return TransferMetrics(engineLabel: engine, fallbackReason: reason, duration: duration, bytes: bytes)
    }
}

private final class DownloadFallback: @unchecked Sendable {
    private let lock = NSLock()
    private var message: String?
    func record(_ reason: String) { lock.withLock { message = reason } }
    var route: DownloadRoute {
        lock.withLock { DownloadRoute(engine: "OpenSSH", reason: message) }
    }
}

/// A lane can fail local validation while its sibling is already transferring.
@MainActor
private final class DownloadWaveRoute {
    private(set) var started = Set<Int>()
    func begin(_ index: Int, route: DownloadRoute, notify: @MainActor @Sendable (DownloadRoute?) -> Void) {
        // A second launch on the same lane is a fallback. Parallel siblings share one label.
        if started.isEmpty || started.contains(index) { notify(route) }
        started.insert(index)
    }
}

enum RemoteDownloader {
    static func download(
        host: String,
        remotePath: String,
        destinationDirectory: URL,
        remoteIsDirectory: Bool,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        session: PorterSSHTransferSession? = nil,
        cancellation: PorterSubprocessCancellation? = nil,
        expectedBytes: Int64? = nil,
        onProgress: (@Sendable (SFTPTransferProgress) -> Void)? = nil
    ) async -> RemoteOperationResult {
        let name = (remotePath as NSString).lastPathComponent
        if let conflict = DownloadStaging.conflict(for: name, in: destinationDirectory) { return conflict }
        do {
            let staging = try DownloadStaging(destination: destinationDirectory)
            defer { staging.cleanup() }
            let result = await fetch(host: host, remotePath: remotePath, destinationDirectory: staging.directory,
                remoteIsDirectory: remoteIsDirectory, configPath: configPath, session: session,
                cancellation: cancellation, expectedBytes: expectedBytes, onProgress: onProgress)
            return staging.publish(name, result: result)
        } catch {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: error.localizedDescription)
        }
    }

    private static func fetch(
        host: String, remotePath: String, destinationDirectory: URL, remoteIsDirectory: Bool,
        configPath: String?, session: PorterSSHTransferSession?, cancellation: PorterSubprocessCancellation? = nil,
        expectedBytes: Int64?, onProgress: (@Sendable (SFTPTransferProgress) -> Void)?,
        onLaunch: (@MainActor @Sendable () -> Void)? = nil
    ) async -> RemoteOperationResult {
        let script: String
        do {
            script = try PorterSFTPBatch.buildDownloadScript(
                remotePath: remotePath,
                localDestinationDirectory: destinationDirectory.path,
                remoteIsDirectory: remoteIsDirectory
            )
        } catch {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: error.localizedDescription)
        }
        let result: (exitCode: Int32, output: String, wasCancelled: Bool)
        if let onProgress {
            result = await PorterSFTPBatch.runWithProgressAsync(host: host, batchScript: script,
                cancellation: cancellation, configPath: configPath, session: session, currentFile: (remotePath as NSString).lastPathComponent,
                expectedBytes: expectedBytes, onLaunch: onLaunch, onProgress: onProgress)
        } else {
            result = await PorterSFTPBatch.runAsync(host: host, batchScript: script, cancellation: cancellation, configPath: configPath, session: session)
        }
        if result.wasCancelled {
            return RemoteOperationResult(status: .cancelled, message: "下载已取消。")
        }

        if result.exitCode == 0 {
            return RemoteOperationResult(
                status: .success,
                message: "下载完成（SFTP）：\(remotePath) → \(destinationDirectory.path)"
            )
        }
        return RemoteOperationResult.subprocessFailure(
            prefix: "下载失败：\(remotePath)",
            exitCode: result.exitCode,
            output: result.output
        )
    }
}

/// A contiguous run of small, regular files. The caller rechecks the remaining
/// requests (including editor activity) at each subprocess boundary.
struct SmallDownloadBatch: Sendable {
    let batch: PorterSFTPBatch.TrackedBatch
    let totalBytes: Int64
    let count: Int

    init?(_ requests: ArraySlice<BrowserDownloadRequest>, isBusy: (BrowserDownloadRequest) -> Bool) {
        guard requests.count > 1, let first = requests.first else { return nil }
        var scripts = [String]()
        var bytes: Int64 = 0
        for request in requests.prefix(64) {
            guard request.host == first.host, request.configPath == first.configPath,
                  request.destination == first.destination, request.entry.fileTypeMarker == "-",
                  !request.entry.isDirectory, let size = request.entry.byteSize, size <= TransferEnginePreferences.smallFileLimit,
                  !isBusy(request),
                  let script = try? PorterSFTPBatch.buildDownloadScript(remotePath: request.remotePath,
                      localDestinationDirectory: request.destination.path, remoteIsDirectory: false)
            else { break }
            scripts.append(script)
            bytes += Int64(size)
        }
        guard scripts.count > 1 else { return nil }
        batch = PorterSFTPBatch.buildTrackedBatch(scripts: scripts)
        totalBytes = bytes
        count = scripts.count
    }

    fileprivate func download(first: BrowserDownloadRequest, session: PorterSSHTransferSession?,
                  onLaunch: @escaping @MainActor @Sendable () -> Void,
                  onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void) async -> [RemoteOperationResult] {
        let result = await PorterSFTPBatch.runWithProgressAsync(host: first.host, batchScript: batch.script,
            configPath: first.configPath, session: session, currentFile: first.entry.name,
            expectedBytes: totalBytes, onLaunch: onLaunch, onProgress: onProgress)
        return outcomes(exitCode: result.exitCode, output: result.output, cancelled: result.wasCancelled)
    }

    // A failed command aborts the SFTP script. Return only the completed prefix
    // and that one failed item so the caller can resume at the unattempted suffix.
    func outcomes(exitCode: Int32, output: String, cancelled: Bool) -> [RemoteOperationResult] {
        let completed = batch.completedCount(exitCode: cancelled ? 130 : exitCode, output: output)
        var results = Array(repeating: RemoteOperationResult(status: .success, message: "下载完成（SFTP）"), count: completed)
        if completed < count {
            results.append(cancelled ? RemoteOperationResult(status: .cancelled, message: "下载已取消。")
                : .subprocessFailure(prefix: "下载失败", exitCode: exitCode, output: batch.diagnostics(output)))
        }
        return results
    }
}

extension RemoteDownloader {
    typealias DownloadRunner = @Sendable (ArraySlice<BrowserDownloadRequest>, PorterSSHTransferSession?,
        @escaping @Sendable (SFTPTransferProgress) -> Void) async -> [RemoteOperationResult]

    /// Preserve selection order even if the second lane completes first. Only
    /// unattempted suffixes are rescheduled after a failed batch command.
    @MainActor
    static func downloadAll(
        _ requests: [BrowserDownloadRequest], session: PorterSSHTransferSession?,
        isBusy: (BrowserDownloadRequest) -> Bool = { _ in false },
        onRoute: @escaping @MainActor @Sendable (DownloadRoute?) -> Void = { _ in },
        onStart: (Int, Int) -> Void = { _, _ in },
        onProgress: @escaping @Sendable (Int, SFTPTransferProgress) -> Void = { _, _ in },
        onResults: ([(Int, RemoteOperationResult)], Set<Int>) -> Void = { _, _ in },
        rust: RustTransfer.Configuration? = .forDownload(),
        runner: DownloadRunner? = nil
    ) async -> [RemoteOperationResult] {
        var outcomes = Array<RemoteOperationResult?>(repeating: nil, count: requests.count)
        var parallel = session != nil || runner != nil
        let rust = runner == nil ? rust : nil
        let manualRust = rust?.automatic == false
        let unavailable = rust == nil && runner == nil ? RustTransfer.unavailableReason : nil
        var cursor = 0
        while cursor < requests.count && !Task.isCancelled {
            if outcomes[cursor] != nil { cursor += 1; continue }
            let window = requests[cursor...].prefix(128)
            let end = window.indices.first { outcomes[$0] != nil } ?? window.endIndex
            let slice = requests[cursor..<end]
            let limit = parallel || rust != nil ? await independentPrefix(slice, largeLimit: manualRust ? 4 : 2) : 0
            if Task.isCancelled { break }
            if isBusy(requests[cursor]) {
                let failure = RemoteOperationResult(status: .failure(exitCode: nil), message: "文件正在同步编辑，请完成同步后重试下载。")
                onRoute(nil)
                outcomes[cursor] = failure
                onResults([(cursor, failure)], [cursor])
                cursor += 1
                continue
            }
            let count = slice.prefix(limit).prefix { !isBusy($0) }.count
            if let rust, rust.shouldDownload(count: count, size: requests[cursor].entry.byteSize) {
                let start = cursor
                let group = slice.prefix(min(count, 64)).prefix { ($0.entry.byteSize ?? .max) <= UInt64(Int64.max) }
                let wave = DownloadWaveRoute()
                onStart(start, group.endIndex)
                let results = await stageLane(group, session: session, onProgress: { onProgress(start, $0) }) {
                    staged, session, progress in
                    let first = staged[staged.startIndex]
                    let items = staged.map { request in
                        RustTransfer.Item(local: request.destination.appendingPathComponent(request.entry.name).path,
                            remote: request.remotePath, size: Int64(clamping: request.entry.byteSize ?? .max))
                    }
                    let fallback = DownloadFallback()
                    if let results = await RustTransfer.run(items: items, upload: false, concurrency: rust.concurrency,
                        host: first.host, configPath: first.configPath, session: session, cancellation: nil,
                        onLaunch: {
                            let route = DownloadRoute(engine: "Rust · 最多 \(rust.concurrency) 路", reason: nil)
                            wave.begin(start, route: route, notify: onRoute)
                        }, onFallback: { fallback.record($0) }, onProgress: progress, helperURL: rust.helper) {
                        return results
                    }
                    return await fetchLane(staged, session: session, onProgress: progress) {
                        wave.begin(start, route: fallback.route, notify: onRoute)
                    }
                }
                let updates = results.enumerated().map { (start + $0.offset, $0.element) }
                for (index, result) in updates { outcomes[index] = result }
                if wave.started.isEmpty { onRoute(nil) }
                onResults(updates, wave.started.isEmpty ? Set(updates.map(\.0)) : [])
                continue
            }
            let lanes: [ArraySlice<BrowserDownloadRequest>]
            if parallel && count >= 2 {
                let half = (count + 1) / 2
                lanes = [slice.prefix(half), slice.dropFirst(half).prefix(count - half)]
            } else {
                let serial = SmallDownloadBatch(slice, isBusy: isBusy)
                lanes = [slice.prefix(serial?.count ?? 1)]
            }
            let start = cursor
            let route = DownloadRoute.openSSH(for: requests[start], requestedRust: manualRust, unavailable: unavailable)
            let wave = DownloadWaveRoute()
            onStart(start, lanes[lanes.count - 1].endIndex)
            let progress = DownloadWaveProgress(lanes: lanes)
            let updates = await withTaskGroup(of: (Int, [RemoteOperationResult]).self) { group in
                for lane in lanes {
                    group.addTask {
                        let report: @Sendable (SFTPTransferProgress) -> Void = { update in
                            progress.publish(update, lane: lane.startIndex) { onProgress(start, $0) }
                        }
                        let results: [RemoteOperationResult]
                        if let runner {
                            await wave.begin(lane.startIndex, route: route, notify: onRoute)
                            results = await runner(lane, session, report)
                        } else {
                            results = await stageLane(lane, session: session, onProgress: report) { staged, session, progress in
                                await fetchLane(staged, session: session, onProgress: progress) {
                                    wave.begin(lane.startIndex, route: route, notify: onRoute)
                                }
                            }
                        }
                        return (lane.startIndex, results)
                    }
                }
                var updates = [(Int, RemoteOperationResult)]()
                for await (index, results) in group {
                    if lanes.count == 2, results.count == 1, let failure = results.first,
                       case .failure(let code?) = failure.status, !progress.hasBytes(lane: index),
                       PorterSFTPBatch.channelRefused(exitCode: code, output: failure.detail ?? "") {
                        parallel = false
                        continue
                    }
                    for (offset, result) in results.enumerated() { updates.append((index + offset, result)) }
                }
                return updates.sorted { $0.0 < $1.0 }
            }
            for (index, result) in updates { outcomes[index] = result }
            if wave.started.isEmpty { onRoute(nil) }
            let localFailures = Set(lanes.map(\.startIndex)).subtracting(wave.started)
            onResults(updates, localFailures)
        }
        return outcomes.map { $0 ?? RemoteOperationResult(status: .cancelled, message: "下载已停止，未完成项目可重试。") }
    }

    /// Only new regular files with distinct destination names can overlap.
    /// lstat also recognizes dangling symlinks. Never follow target aliases.
    static func independentPrefix(_ requests: ArraySlice<BrowserDownloadRequest>, largeLimit: Int = 2) async -> Int {
        guard let first = requests.first else { return 0 }
        var names = Set<String>()
        var count = 0
        let small = (first.entry.byteSize ?? .max) <= TransferEnginePreferences.smallFileLimit
        for request in requests.prefix(small ? 128 : largeLimit) {
            let entry = request.entry
            guard !Task.isCancelled, request.host == first.host, request.configPath == first.configPath,
                  request.destination == first.destination, entry.fileTypeMarker == "-", !entry.isDirectory,
                  let size = entry.byteSize, (size <= TransferEnginePreferences.smallFileLimit) == small,
                  entry.name != ".", entry.name != "..", !entry.name.isEmpty,
                  (try? PorterSFTPBatch.buildDownloadScript(remotePath: request.remotePath,
                      localDestinationDirectory: request.destination.path, remoteIsDirectory: false)) != nil,
                  (request.remotePath as NSString).lastPathComponent == entry.name,
                  names.insert(TransferName.key(entry.name)).inserted else { break }
            var metadata = stat()
            let path = request.destination.appendingPathComponent(entry.name).path
            guard lstat(path, &metadata) == -1, errno == ENOENT else { break }
            count += 1
        }
        return count
    }

    static func stageLane(_ requests: ArraySlice<BrowserDownloadRequest>, session: PorterSSHTransferSession?,
                          onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void,
                          fetcher: DownloadRunner) async -> [RemoteOperationResult] {
        guard let first = requests.first else { return [] }
        var names = Set<String>()
        var prefix = [BrowserDownloadRequest]()
        for request in requests {
            let name = request.entry.name
            guard request.destination == first.destination,
                  (request.remotePath as NSString).lastPathComponent == name else {
                if prefix.isEmpty { return [.init(status: .failure(exitCode: nil), message: "下载路径和文件名不一致。")] }
                break
            }
            if let conflict = DownloadStaging.conflict(for: name, in: first.destination) {
                if prefix.isEmpty { return [conflict] }
                break
            }
            guard names.insert(TransferName.key(name)).inserted else { break }
            prefix.append(request)
        }
        do {
            let staging = try DownloadStaging(destination: first.destination)
            defer { staging.cleanup() }
            let staged = prefix.map {
                BrowserDownloadRequest(host: $0.host, configPath: $0.configPath, entry: $0.entry,
                    remotePath: $0.remotePath, destination: staging.directory)
            }
            let results = await fetcher(staged[...], session, onProgress)
            return zip(prefix, results).map { staging.publish($0.entry.name, result: $1) }
        } catch {
            return [.init(status: .failure(exitCode: nil), message: error.localizedDescription)]
        }
    }

    private static func fetchLane(_ requests: ArraySlice<BrowserDownloadRequest>, session: PorterSSHTransferSession?,
                                  onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void,
                                  onLaunch: @escaping @MainActor @Sendable () -> Void) async -> [RemoteOperationResult] {
        let first = requests[requests.startIndex]
        if let batch = SmallDownloadBatch(requests, isBusy: { _ in false }) {
            return await batch.download(first: first, session: session, onLaunch: onLaunch, onProgress: onProgress)
        }
        return [await fetch(host: first.host, remotePath: first.remotePath,
            destinationDirectory: first.destination, remoteIsDirectory: first.entry.isDirectory,
            configPath: first.configPath, session: session,
            expectedBytes: first.entry.isDirectory ? nil : first.entry.byteSize.map { Int64(clamping: $0) },
            onProgress: onProgress, onLaunch: onLaunch)]
    }
}

private final class DownloadWaveProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [Int: Int64] = [:]
    private let started = ProcessInfo.processInfo.systemUptime
    private let total: Int64?

    init(lanes: [ArraySlice<BrowserDownloadRequest>]) {
        guard lanes.count == 2 else { total = nil; return }
        var count: Int64 = 0
        for item in lanes.joined() {
            guard let size = item.entry.byteSize, size <= UInt64(Int64.max - count) else { total = nil; return }
            count += Int64(size)
        }
        total = count
    }

    func hasBytes(lane: Int) -> Bool { lock.withLock { bytes[lane, default: 0] > 0 } }

    func publish(_ update: SFTPTransferProgress, lane: Int, emit: (SFTPTransferProgress) -> Void) {
        lock.withLock {
            bytes[lane] = update.transferredBytes
            guard let total else { return emit(update) }
            let sum = bytes.values.reduce(Int64(0)) { $0 + min($1, Int64.max - $0) }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let speed = elapsed > 0.25 && sum > 0 ? Double(sum) / elapsed : nil
            let expected = sum <= total ? total : nil
            emit(SFTPTransferProgress(currentFile: update.currentFile, transferredBytes: sum,
                totalBytes: expected, bytesPerSecond: speed,
                estimatedTimeRemaining: expected.flatMap { n in speed.map { Double(n - sum) / $0 } },
                hasByteProgress: sum > 0 || total == 0))
        }
    }
}
