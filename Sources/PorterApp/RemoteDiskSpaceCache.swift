import Foundation
import PorterCore

/// Directory-scoped: two paths on one host can belong to different filesystems.
actor RemoteDiskSpaceCache {
    struct Key: Hashable, Sendable {
        let configPath: String?
        let host: String
        let directory: String

        init(configPath: String?, host: String, directory: String) {
            // Match OpenSSH's effective config identity, including its default path.
            self.configPath = SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath).last
            self.host = host
            self.directory = directory
        }
    }

    typealias Result = RemoteOperationResultWithValue<String>
    typealias Loader = @Sendable (Key) async -> Result
    static let shared = RemoteDiskSpaceCache()

    private struct Cached {
        let result: Result
        let inserted: ContinuousClock.Instant
    }
    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Result, Never>]
    }

    private let lifetime: Duration
    private let capacity: Int
    private let loader: Loader
    private var cached: [Key: Cached] = [:]
    private var pending: [Key: Pending] = [:]

    init(lifetime: Duration = .seconds(30), capacity: Int = 100, loader: @escaping Loader = { key in
        await RemoteDiskSpaceService.fetch(host: key.host, directory: key.directory, configPath: key.configPath)
    }) {
        self.lifetime = lifetime
        self.capacity = max(0, capacity)
        self.loader = loader
    }

    func fetch(_ key: Key) async -> Result {
        guard !Task.isCancelled else { return Self.cancelled }
        let now = ContinuousClock.now
        cached = cached.filter { $0.value.inserted.duration(to: now) < lifetime }
        if let hit = cached[key] { return hit.result }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: Self.cancelled)
                    return
                }
                if pending[key] != nil {
                    pending[key]?.waiters[waiterID] = continuation
                    return
                }
                let requestID = UUID()
                let task = Task {
                    let result = await loader(key)
                    complete(key, requestID: requestID, result: result)
                }
                pending[key] = Pending(id: requestID, task: task, waiters: [waiterID: continuation])
            }
        } onCancel: {
            Task { await self.cancel(key, waiterID: waiterID) }
        }
    }

    func waiterCount(for key: Key) -> Int {
        pending[key]?.waiters.count ?? 0
    }

    private func complete(_ key: Key, requestID: UUID, result: Result) {
        guard let request = pending[key], request.id == requestID else { return }
        pending[key] = nil
        if case .success(let summary, _) = result, !summary.isEmpty, capacity > 0 {
            cached[key] = Cached(result: result, inserted: .now)
            if cached.count > capacity, let oldest = cached.min(by: { $0.value.inserted < $1.value.inserted })?.key {
                cached[oldest] = nil
            }
        }
        for waiter in request.waiters.values { waiter.resume(returning: result) }
    }

    private func cancel(_ key: Key, waiterID: UUID) {
        guard let waiter = pending[key]?.waiters.removeValue(forKey: waiterID) else { return }
        waiter.resume(returning: Self.cancelled)
        if pending[key]?.waiters.isEmpty == true {
            let task = pending.removeValue(forKey: key)?.task
            task?.cancel()
        }
    }

    private static var cancelled: Result {
        .failure(RemoteOperationResult(status: .cancelled, message: "远端请求已取消。"))
    }
}
