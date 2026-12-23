import Foundation
import PorterCore

/// A bounded cache independent of UI state, with explicit time inputs for expiry tests.
struct RemoteListingCache<Key: Hashable> {
    struct Value {
        let pwd: String
        let entries: [RemoteListingEntry]
        let fetchedAt: Date
        let estimatedBytes: Int
    }

    var ttl: TimeInterval = 30
    var directoryLimit = 100
    var entryLimit = 50_000
    var byteLimit = 32 * 1_024 * 1_024
    private(set) var values: [Key: Value] = [:]

    var nextExpiry: Date? { values.values.map { $0.fetchedAt.addingTimeInterval(ttl) }.min() }

    mutating func value(forKey key: Key, now: Date = Date()) -> Value? {
        prune(now: now)
        return values[key]
    }

    mutating func removeValue(forKey key: Key) {
        values.removeValue(forKey: key)
    }

    mutating func insert(pwd: String, entries: [RemoteListingEntry], estimatedBytes: Int, forKey key: Key, now: Date = Date()) {
        values.removeValue(forKey: key)
        prune(now: now)
        // An oversized listing should not evict every useful small directory.
        guard entries.count <= entryLimit, estimatedBytes <= byteLimit else { return }
        values[key] = Value(pwd: pwd, entries: entries, fetchedAt: now, estimatedBytes: estimatedBytes)
        prune(now: now)
    }

    mutating func prune(now: Date = Date()) {
        values = values.filter { now.timeIntervalSince($0.value.fetchedAt) < ttl }
        var entryCount = values.values.reduce(0) { $0 + $1.entries.count }
        var byteCount = values.values.reduce(0) { $0 + $1.estimatedBytes }
        for (key, value) in values.sorted(by: { $0.value.fetchedAt < $1.value.fetchedAt }) {
            guard values.count > directoryLimit || entryCount > entryLimit || byteCount > byteLimit else { break }
            values.removeValue(forKey: key)
            entryCount -= value.entries.count
            byteCount -= value.estimatedBytes
        }
    }

    static func estimatedBytes(for entries: [RemoteListingEntry], pwd: String) -> Int {
        // Include struct storage plus UTF-8 payload with headroom for NSString bridging/allocations.
        entries.reduce(pwd.utf8.count + 256) { total, entry in
            let strings = [entry.name, entry.permissions, entry.modifiedDisplay, entry.sizeDisplay,
                           entry.kindLabel, entry.fileTypeMarker, entry.sortKey]
            return total + MemoryLayout<RemoteListingEntry>.stride + strings.reduce(0) { $0 + $1.utf8.count * 2 + 32 }
        }
    }
}
