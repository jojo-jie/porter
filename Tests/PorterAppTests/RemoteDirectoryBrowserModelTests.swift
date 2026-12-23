import Foundation
import PorterCore
import Testing
@testable import PorterApp

private actor ListingResponses {
    private var pending: [String: CheckedContinuation<RemoteDirectoryListingResult, Never>] = [:]
    private var observers: [String: CheckedContinuation<Void, Never>] = [:]

    func fetch(path: String) async -> RemoteDirectoryListingResult {
        await withCheckedContinuation { continuation in
            pending[path] = continuation
            observers.removeValue(forKey: path)?.resume()
        }
    }

    func waitForRequest(_ path: String) async {
        if pending[path] != nil { return }
        await withCheckedContinuation { observers[path] = $0 }
    }

    func complete(_ path: String, entries: [RemoteListingEntry] = []) {
        pending.removeValue(forKey: path)?.resume(returning: .success(pwd: path, entries: entries))
    }
}

@MainActor
struct RemoteDirectoryBrowserModelTests {
    @Test func cachedNavigationInvalidatesPendingResponse() async {
        let responses = ListingResponses()
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/cached") { _, path, _ in
            await responses.fetch(path: path)
        }
        let initial = Task { await model.refreshList() }
        await responses.waitForRequest("/cached")
        await responses.complete("/cached", entries: [.parentDirectory])
        await initial.value
        #expect(model.resolvedPWD == "/cached")

        let staleRefresh = Task { await model.refreshList(force: true) }
        await responses.waitForRequest("/cached")
        model.replacePathAndReload(["/", "other"])
        #expect(model.isLoading)
        #expect(model.entries.isEmpty)
        #expect(model.resolvedPWD.isEmpty)
        await responses.waitForRequest("/other")
        model.goBack()
        #expect(!model.isLoading)
        #expect(model.resolvedPWD == "/cached")
        await responses.complete("/cached", entries: [])
        await staleRefresh.value
        #expect(model.entries == [.parentDirectory])
        await responses.complete("/other")
    }

    @Test func cancellationRejectsLateResponse() async {
        let responses = ListingResponses()
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/waiting") { _, path, _ in
            await responses.fetch(path: path)
        }
        let refresh = Task { await model.refreshList() }
        await responses.waitForRequest("/waiting")
        model.cancelListing()
        await responses.complete("/waiting", entries: [.parentDirectory])
        await refresh.value
        #expect(!model.isLoading)
        #expect(model.entries.isEmpty)
        #expect(model.resolvedPWD.isEmpty)
    }

    @Test func cancellingRefreshPropagatesToFetcher() async {
        let responses = ListingResponses()
        let cancellation = PorterSubprocessCancellation()
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/cancel") { _, path, _ in
            await withTaskCancellationHandler {
                await responses.fetch(path: path)
            } onCancel: {
                cancellation.cancel()
            }
        }
        let refresh = Task { await model.refreshList() }
        await responses.waitForRequest("/cancel")
        refresh.cancel()
        #expect(cancellation.isCancelled)
        await responses.complete("/cancel", entries: [.parentDirectory])
        await refresh.value
        #expect(!model.isLoading)
        #expect(model.entries.isEmpty)
    }

    @Test func cacheSeparatesConfigurationFilesForSameAliasAndPath() async {
        let alias = UUID().uuidString
        let firstEntries = [entry("first-config", size: 1)]
        let secondEntries = [entry("second-config", size: 2)]
        let first = RemoteDirectoryBrowserModel(hostAlias: alias, initialPath: "/shared", configPath: "/fixtures/first.conf") { _, _, _ in
            .success(pwd: "/shared", entries: firstEntries)
        }
        await first.refreshList()
        let second = RemoteDirectoryBrowserModel(hostAlias: alias, initialPath: "/shared", configPath: "/fixtures/second.conf") { _, _, _ in
            .success(pwd: "/shared", entries: secondEntries)
        }
        await second.refreshList()
        #expect(second.entries == secondEntries)

        let firstAgain = RemoteDirectoryBrowserModel(hostAlias: alias, initialPath: "/shared", configPath: "/fixtures/first.conf") { _, _, _ in
            Issue.record("相同配置的有效缓存应直接复用")
            return .invalidFormat
        }
        await firstAgain.refreshList()
        #expect(firstAgain.entries == firstEntries)
    }

    @Test func filteringPreservesParentAndNaturalSort() async {
        let entries = [entry("file10", size: 10), .parentDirectory, entry("file2", size: 2), entry("notes", size: 0)]
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/listing") { _, _, _ in
            .success(pwd: "/listing", entries: entries)
        }
        await model.refreshList()
        #expect(model.displayedEntries.map(\.name) == ["..", "file2", "file10", "notes"])
        model.filterText = " FILE "
        #expect(model.displayedEntries.map(\.name) == ["..", "file2", "file10"])
        model.sortField = .size
        model.sortDirection = .descending
        #expect(model.displayedEntries.map(\.name) == ["..", "file10", "file2"])
        model.filterText = "missing"
        #expect(model.displayedEntries.map(\.name) == [".."])
    }

    @Test func largeListingKeepsLatestSortAndFilter() async {
        let entries = (0..<10_000).reversed().map { entry("file\($0)", size: UInt64($0)) } + [.parentDirectory]
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/large") { _, _, _ in
            .success(pwd: "/large", entries: entries)
        }
        await model.refreshList()
        #expect(model.displayedEntries.count == 10_001)
        #expect(model.displayedEntries.prefix(3).map(\.name) == ["..", "file0", "file1"])
        model.filterText = "file99"
        let previousRows = model.displayedEntries
        model.sortField = .size
        model.sortDirection = .descending
        #expect(model.displayedEntries == previousRows)
        #expect(model.isProcessingEntries)
        model.filterText = " FILE999 "
        await model.waitForDisplayedEntries()
        #expect(!model.isProcessingEntries)
        #expect(model.displayedEntries.map(\.name) == [".."] + (9990...9999).reversed().map { "file\($0)" } + ["file999"])
        model.filterText = "missing"
        model.filterText = "file1234"
        await model.waitForDisplayedEntries()
        #expect(model.displayedEntries.map(\.name) == ["..", "file1234"])
        model.filterText = "file12"
        model.filterText = ""
        await model.waitForDisplayedEntries()
        #expect(model.displayedEntries.count == 10_001)
        #expect(model.displayedEntries.prefix(3).map(\.name) == ["..", "file9999", "file9998"])
    }

    @Test func navigationAndCancellationDiscardPendingLargeProjection() async {
        let entries = (0..<10_000).map { entry("file\($0)", size: UInt64($0)) }
        let responses = ListingResponses()
        let model = RemoteDirectoryBrowserModel(hostAlias: UUID().uuidString, initialPath: "/large") { _, path, _ in
            if path == "/large" { return .success(pwd: path, entries: entries) }
            return await responses.fetch(path: path)
        }
        await model.refreshList()
        model.filterText = "file9"
        model.replacePathAndReload(["/", "new"])
        #expect(model.displayedEntries.isEmpty)
        await responses.waitForRequest("/new")
        model.cancelListing()
        await responses.complete("/new", entries: [.parentDirectory])
        await model.waitForDisplayedEntries()
        #expect(model.displayedEntries.isEmpty)
    }

    private func entry(_ name: String, size: UInt64) -> RemoteListingEntry {
        RemoteListingEntry(
            name: name, permissions: "-rw-r--r--", modifiedDisplay: "", sizeDisplay: "", kindLabel: "文件",
            fileTypeMarker: "-", isDirectory: false, navigable: true, sortKey: "", byteSize: size
        )
    }
}
