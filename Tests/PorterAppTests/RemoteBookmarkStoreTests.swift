import Foundation
import Testing
@testable import PorterApp

@MainActor
struct RemoteBookmarkStoreTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "porter.bookmark.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func migratesAllHostsAndPreservesOriginalBytes() throws {
        try withDefaults { defaults in
            let legacy = ["fixture-a": ["~/uploads", "/srv/space ' quotes", "/"], "fixture-b": ["~/uploads", "~"]]
            let data = try JSONEncoder().encode(legacy)
            defaults.set(data, forKey: RemoteBookmarkStore.legacyDefaultsKey)
            let store = RemoteBookmarkStore(defaults: defaults)
            for (host, paths) in legacy {
                #expect(store.bookmarks(for: host) == paths)
                #expect(store.entries(for: host).allSatisfy { $0.name == nil })
            }
            #expect(defaults.data(forKey: RemoteBookmarkStore.legacyDefaultsKey) == data)
            #expect(defaults.data(forKey: RemoteBookmarkStore.defaultsKey) != nil)
            store.rename("~/uploads", name: "上线目录", for: "fixture-a")
            let reloaded = RemoteBookmarkStore(defaults: defaults)
            #expect(reloaded.entries(for: "fixture-a").first?.name == "上线目录")
            #expect(reloaded.entries(for: "fixture-b").first?.name == nil)
            #expect(defaults.data(forKey: RemoteBookmarkStore.legacyDefaultsKey) == data)
        }
    }

    @Test func namingDeduplicationAndFallback() throws {
        try withDefaults { defaults in
            let store = RemoteBookmarkStore(defaults: defaults)
            store.add("  ~/uploads  ", for: "fixture", name: "  发布  ")
            store.add("~/uploads", for: "fixture", name: "重复添加不能改名")
            #expect(store.entries(for: "fixture").count == 1)
            #expect(store.entries(for: "fixture").first?.displayName == "发布")
            store.rename("~/uploads", name: " \n ", for: "fixture")
            #expect(store.entries(for: "fixture").first?.name == nil)
            #expect(store.entries(for: "fixture").first?.displayName == "uploads")
            store.rename("/missing", name: "不存在", for: "fixture")
            #expect(store.entries(for: "fixture").count == 1)
            #expect(RemoteBookmark(path: "/").displayName == "根目录")
            #expect(RemoteBookmark(path: "~/").displayName == "主目录")
        }
    }

    @Test func undoRestoresNameWithoutOverwritingNewerBookmark() throws {
        try withDefaults { defaults in
            let store = RemoteBookmarkStore(defaults: defaults)
            store.add("/srv/app", for: "fixture", name: "发布目录")
            let removed = try #require(store.remove("/srv/app", for: "fixture"))
            #expect(store.bookmarks(for: "fixture").isEmpty)
            store.restore(removed, for: "fixture")
            #expect(store.entries(for: "fixture") == [removed])
            #expect(RemoteBookmarkStore(defaults: defaults).entries(for: "fixture") == [removed])
            store.remove("/srv/app", for: "fixture")
            store.add("/srv/app", for: "fixture", name: "新名称")
            store.restore(removed, for: "fixture")
            #expect(store.entries(for: "fixture").count == 1)
            #expect(store.entries(for: "fixture").first?.name == "新名称")
            #expect(store.entries(for: "other-host").isEmpty)
        }
    }

    @Test func migrationDeduplicatesExactPathsWithoutDeletingLegacyBackup() throws {
        try withDefaults { defaults in
            let data = try JSONEncoder().encode(["fixture": ["/srv/app", "/srv/app", "~/app"]])
            defaults.set(data, forKey: RemoteBookmarkStore.legacyDefaultsKey)
            let store = RemoteBookmarkStore(defaults: defaults)
            #expect(store.bookmarks(for: "fixture") == ["/srv/app", "~/app"])
            #expect(defaults.data(forKey: RemoteBookmarkStore.legacyDefaultsKey) == data)
        }
    }
}
