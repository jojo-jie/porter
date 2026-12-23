import Foundation
import PorterCore
import Testing
@testable import PorterApp

struct RemoteListingCacheTests {
    @Test func expiryRemovesStoredEntries() {
        var cache = RemoteListingCache<String>()
        let now = Date(timeIntervalSince1970: 1_000)
        cache.insert(pwd: "/", entries: [.parentDirectory], estimatedBytes: 100, forKey: "old", now: now)
        #expect(cache.value(forKey: "old", now: now.addingTimeInterval(29)) != nil)
        #expect(cache.value(forKey: "old", now: now.addingTimeInterval(30)) == nil)
        #expect(cache.values.isEmpty)
        #expect(cache.nextExpiry == nil)
    }

    @Test func budgetsEvictOldestAndSkipOversizedListings() {
        var cache = RemoteListingCache<String>()
        cache.entryLimit = 3
        cache.byteLimit = 250
        let now = Date(timeIntervalSince1970: 1_000)
        cache.insert(pwd: "/", entries: [.parentDirectory, .parentDirectory], estimatedBytes: 100, forKey: "old", now: now)
        cache.insert(pwd: "/", entries: [.parentDirectory, .parentDirectory], estimatedBytes: 100, forKey: "new", now: now.addingTimeInterval(1))
        #expect(cache.values["old"] == nil)
        #expect(cache.values["new"] != nil)
        cache.insert(pwd: "/", entries: [.parentDirectory], estimatedBytes: 200, forKey: "bytes", now: now.addingTimeInterval(2))
        #expect(cache.values["new"] == nil)
        #expect(cache.values["bytes"] != nil)
        cache.insert(pwd: "/", entries: [.parentDirectory], estimatedBytes: 300, forKey: "huge", now: now.addingTimeInterval(3))
        #expect(cache.values["huge"] == nil)
        #expect(cache.values["bytes"] != nil)
        cache.insert(pwd: "/", entries: Array(repeating: .parentDirectory, count: 4), estimatedBytes: 100, forKey: "huge-count", now: now.addingTimeInterval(3))
        #expect(cache.values["huge-count"] == nil)
        #expect(cache.values["bytes"] != nil)
        cache.directoryLimit = 1
        cache.insert(pwd: "/", entries: [], estimatedBytes: 0, forKey: "last", now: now.addingTimeInterval(4))
        #expect(cache.values.count == 1)
        #expect(cache.values["last"] != nil)
    }

    @Test func parserDefaultOrderingIsPreservedWhenBrowserSkipsSort() {
        let output = "/fixtures\n___PORTER_LS_BEGIN___\n-rw-r--r-- 1 user group 2 2026-01-01 12:00 a\ndrwxr-xr-x 1 user group 0 2026-01-01 12:00 z"
        guard case .success(_, let sorted) = RemoteListingParser.parseOutput(output, segmentsSnapshot: ["/", "fixtures"]),
              case .success(_, let unsorted) = RemoteListingParser.parseOutput(output, segmentsSnapshot: ["/", "fixtures"], sortEntries: false) else {
            Issue.record("Valid listing should parse")
            return
        }
        #expect(sorted.map(\.name) == ["..", "z", "a"])
        #expect(unsorted.map(\.name) == ["..", "a", "z"])
        #expect(Set(sorted) == Set(unsorted))
    }
}
