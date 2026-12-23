import Foundation
import PorterCore
import Testing
@testable import PorterApp

struct RemoteDiskSpaceCacheTests {
    private actor Loader {
        var calls = 0
        var cancellations = 0
        let delay: Duration
        let succeeds: Bool
        init(delay: Duration = .zero, succeeds: Bool = true) {
            self.delay = delay
            self.succeeds = succeeds
        }
        func load(_ key: RemoteDiskSpaceCache.Key) async -> RemoteDiskSpaceCache.Result {
            calls += 1
            do { try await Task.sleep(for: delay) } catch {
                cancellations += 1
                return .failure(.init(status: .cancelled, message: "cancelled"))
            }
            return succeeds ? .success(key.directory, message: "ok") : .failure(.init(status: .failure(exitCode: 1), message: "failed"))
        }
    }
    private let key = RemoteDiskSpaceCache.Key(configPath: nil, host: "test-host", directory: "/one")

    @Test func configIdentityMatchesSSHArguments() {
        let defaultKey = RemoteDiskSpaceCache.Key(configPath: "~/.ssh/config", host: key.host, directory: key.directory)
        #expect(defaultKey == key)
        let custom = RemoteDiskSpaceCache.Key(configPath: "/test/other/../config", host: key.host, directory: key.directory)
        #expect(custom == .init(configPath: "/test/config", host: key.host, directory: key.directory))
    }

    @Test func cachesSuccessAndSeparatesConfigHostAndDirectory() async {
        let loader = Loader()
        let cache = RemoteDiskSpaceCache(loader: { await loader.load($0) })
        _ = await cache.fetch(key)
        _ = await cache.fetch(key)
        _ = await cache.fetch(.init(configPath: "/test/config", host: key.host, directory: key.directory))
        _ = await cache.fetch(.init(configPath: nil, host: "another-host", directory: key.directory))
        _ = await cache.fetch(.init(configPath: nil, host: key.host, directory: "/two"))
        #expect(await loader.calls == 4)
    }

    @Test func expirationCapacityAndFailuresPermitRetry() async {
        let loader = Loader()
        let expired = RemoteDiskSpaceCache(lifetime: .zero, loader: { await loader.load($0) })
        _ = await expired.fetch(key)
        _ = await expired.fetch(key)
        #expect(await loader.calls == 2)
        let bounded = RemoteDiskSpaceCache(capacity: 1, loader: { await loader.load($0) })
        _ = await bounded.fetch(key)
        _ = await bounded.fetch(.init(configPath: nil, host: key.host, directory: "/two"))
        _ = await bounded.fetch(key)
        #expect(await loader.calls == 5)
        let failed = Loader(succeeds: false)
        let cache = RemoteDiskSpaceCache(loader: { await failed.load($0) })
        _ = await cache.fetch(key)
        _ = await cache.fetch(key)
        #expect(await failed.calls == 2)
    }

    private actor GatedLoader {
        var calls = 0
        var cancellations = 0
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        func load(_ key: RemoteDiskSpaceCache.Key) async -> RemoteDiskSpaceCache.Result {
            calls += 1
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() }
                    else { waiters[id] = continuation }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            if Task.isCancelled {
                cancellations += 1
                return .failure(.init(status: .cancelled, message: "cancelled"))
            }
            return .success(key.directory, message: "ok")
        }
        private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }
        func finish() {
            let active = waiters
            waiters.removeAll()
            for waiter in active.values { waiter.resume() }
        }
        var activeCount: Int { waiters.count }
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(await condition())
    }

    @Test func concurrentWaitersShareRequestAndCancellationDoesNotCancelOtherWaiter() async {
        let loader = GatedLoader()
        let cache = RemoteDiskSpaceCache(loader: { await loader.load($0) })
        let first = Task { await cache.fetch(key) }
        let second = Task { await cache.fetch(key) }
        await waitUntil { await cache.waiterCount(for: key) == 2 }
        await waitUntil { await loader.activeCount == 1 }
        first.cancel()
        let firstResult = await first.value
        if case .failure(let failure) = firstResult { #expect(failure.wasCancelled) }
        else { Issue.record("Cancelled waiter received a success") }
        await loader.finish()
        #expect(await second.value.value == key.directory)
        #expect(await loader.calls == 1)
        #expect(await loader.cancellations == 0)
    }

    @Test func lastWaiterCancellationStopsRequestAndDoesNotCacheIt() async {
        let loader = GatedLoader()
        let cache = RemoteDiskSpaceCache(loader: { await loader.load($0) })
        let first = Task { await cache.fetch(key) }
        await waitUntil { await loader.activeCount == 1 }
        first.cancel()
        _ = await first.value
        await waitUntil { await loader.cancellations == 1 }
        let retry = Task { await cache.fetch(key) }
        await waitUntil { await loader.activeCount == 1 }
        await loader.finish()
        #expect(await retry.value.value == key.directory)
        #expect(await loader.calls == 2)
        #expect(await loader.cancellations == 1)
    }
}
