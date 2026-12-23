import Foundation
import PorterCore

@MainActor
final class RemoteDirectoryBrowserModel: ObservableObject {
    typealias ListingFetcher = @Sendable (String, String, [String]) async -> RemoteDirectoryListingResult

    enum ListingSortField: String, CaseIterable, Sendable {
        case name, modified, size, kind
        var title: String {
            switch self {
            case .name: "名称"
            case .modified: "修改时间"
            case .size: "大小"
            case .kind: "类型"
            }
        }
    }

    enum ListingSortDirection: Sendable {
        case ascending, descending
        var toggled: Self { self == .ascending ? .descending : .ascending }
    }

    private struct ListingCacheKey: Hashable {
        let configPath: String?
        let hostAlias: String
        let path: String
    }

    private static var listingCache = RemoteListingCache<ListingCacheKey>()
    private static var cacheExpiryTask: Task<Void, Never>?
    static let backgroundProcessingThreshold = 1_000

    let hostAlias: String
    let configPath: String?

    @Published private(set) var segments: [String]
    @Published private(set) var entries: [RemoteListingEntry] = [] {
        didSet { rebuildSortedEntries(clearDisplayed: true) }
    }
    @Published private(set) var isProcessingEntries = false
    @Published private(set) var displayedEntries: [RemoteListingEntry] = []
    @Published var filterText = "" {
        didSet { if filterText != oldValue { updateDisplayedEntries(debounce: true) } }
    }
    @Published var sortField: ListingSortField = .name {
        didSet { if sortField != oldValue { rebuildSortedEntries() } }
    }
    @Published var sortDirection: ListingSortDirection = .ascending {
        didSet { if sortDirection != oldValue { rebuildSortedEntries() } }
    }
    private var sortedEntries: [RemoteListingEntry] = []
    private var sortTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    private var sortRevision: UInt64 = 0
    private var filterRevision: UInt64 = 0
    private let fetchListing: ListingFetcher
    private var listingTask: Task<Void, Never>?
    @Published private(set) var resolvedPWD: String = ""
    @Published var isLoading = false
    @Published var errorMessage: String?

    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false

    private var pastSegments: [[String]] = []
    private var futureSegments: [[String]] = []

    /// Invalidates in-flight list fetches so stale SSH results cannot overwrite a newer directory.
    private var activeListRequestID: UInt64 = 0

    var currentLogicalPath: String { RemotePathCodec.join(segments) }

    init(
        hostAlias: String,
        initialPath: String,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        fetchListing: ListingFetcher? = nil
    ) {
        self.configPath = configPath
        self.fetchListing = fetchListing ?? { host, path, segments in
            let cancellation = PorterSubprocessCancellation()
            return await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    RemoteDirectoryListingService.fetch(
                        host: host, path: path, segmentsSnapshot: segments, sortEntries: false,
                        cancellation: cancellation, configPath: configPath
                    )
                }.value
            } onCancel: {
                cancellation.cancel()
            }
        }
        self.hostAlias = hostAlias
        self.segments = RemotePathCodec.split(initialPath)
    }

    private func beginListLoad() -> UInt64 {
        activeListRequestID &+= 1
        isLoading = true
        errorMessage = nil
        return activeListRequestID
    }

    func replacePathAndReload(_ newSegments: [String]) {
        guard newSegments != segments else { return }
        pastSegments.append(segments)
        futureSegments.removeAll()
        segments = newSegments
        syncHistoryFlags()
        startListing(for: newSegments, force: false)
    }

    func goBack() {
        guard let prev = pastSegments.popLast() else { return }
        futureSegments.insert(segments, at: 0)
        segments = prev
        syncHistoryFlags()
        startListing(for: prev, force: false)
    }

    func goForward() {
        guard !futureSegments.isEmpty else { return }
        let next = futureSegments.removeFirst()
        pastSegments.append(segments)
        segments = next
        syncHistoryFlags()
        startListing(for: next, force: false)
    }

    func goToParent() {
        guard let parent = RemotePathCodec.parent(of: segments) else { return }
        replacePathAndReload(parent)
    }

    func openEntry(_ entry: RemoteListingEntry) {
        if entry.name == ".." {
            goToParent()
            return
        }
        guard entry.navigable, entry.isDirectory else { return }
        replacePathAndReload(RemotePathCodec.appendComponent(segments, entry.name))
    }

    func openPathFromCurrentDirectory(_ rawPath: String) {
        replacePathAndReload(RemotePathCodec.resolve(rawPath, against: segments))
    }

    func goToBreadcrumb(index: Int) {
        guard index >= 0, index < segments.count else { return }
        let prefix = Array(segments.prefix(index + 1))
        guard prefix != segments else { return }
        replacePathAndReload(prefix)
    }

    /// Full remote path for an item listed in the current directory (`pwd` / logical path).
    func remotePathInCurrentDirectory(named name: String) -> String {
        let base = resolvedPWD.isEmpty ? currentLogicalPath : resolvedPWD
        if base == "/" {
            return "/\(name)"
        }
        return base.hasSuffix("/") ? "\(base)\(name)" : "\(base)/\(name)"
    }

    func remotePath(for entry: RemoteListingEntry) -> String {
        remotePathInCurrentDirectory(named: entry.name)
    }

    func refreshList(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        guard let task = startListing(for: segments, force: force) else {
            await waitForDisplayedEntries()
            return
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func invalidateCurrentListingCache() {
        Self.listingCache.removeValue(forKey: cacheKey(for: segments))
    }

    func cancelListing() {
        activeListRequestID &+= 1
        listingTask?.cancel()
        listingTask = nil
        sortTask?.cancel()
        filterTask?.cancel()
        sortRevision &+= 1
        filterRevision &+= 1
        sortTask = nil
        filterTask = nil
        isProcessingEntries = false
        isLoading = false
    }

    @discardableResult
    private func startListing(for segmentsSnapshot: [String], force: Bool) -> Task<Void, Never>? {
        listingTask?.cancel()
        // Even a cache hit must invalidate an earlier in-flight network response.
        let requestID = beginListLoad()
        if !force, applyCachedListingIfFresh(for: segmentsSnapshot) {
            listingTask = nil
            return nil
        }
        // Never expose the previous directory's entries or resolved path under a new breadcrumb.
        entries = []
        resolvedPWD = ""
        let task = Task { await performListFetch(requestID: requestID, segmentsSnapshot: segmentsSnapshot) }
        listingTask = task
        return task
    }

    func invalidateListingCache(for segments: [String]) {
        Self.listingCache.removeValue(forKey: cacheKey(for: segments))
    }

    private func cacheKey(for segments: [String]) -> ListingCacheKey {
        ListingCacheKey(configPath: configPath, hostAlias: hostAlias, path: RemotePathCodec.join(segments))
    }

    private func applyCachedListingIfFresh(for segmentsSnapshot: [String]) -> Bool {
        guard let cached = Self.listingCache.value(forKey: cacheKey(for: segmentsSnapshot)) else { return false }
        isLoading = false
        errorMessage = nil
        resolvedPWD = cached.pwd
        entries = cached.entries
        syncHistoryFlags()
        return true
    }

    private func storeListingCache(segmentsSnapshot: [String], pwd: String, entries: [RemoteListingEntry], estimatedBytes: Int) {
        Self.listingCache.insert(pwd: pwd, entries: entries, estimatedBytes: estimatedBytes, forKey: cacheKey(for: segmentsSnapshot))
        Self.scheduleCacheExpiry()
    }

    private static func scheduleCacheExpiry() {
        cacheExpiryTask?.cancel()
        guard let expiry = listingCache.nextExpiry else { return }
        cacheExpiryTask = Task {
            do {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            } catch { return }
            listingCache.prune()
            scheduleCacheExpiry()
        }
    }

    private func performListFetch(requestID: UInt64, segmentsSnapshot: [String]) async {
        defer {
            if requestID == activeListRequestID {
                isLoading = false
                listingTask = nil
            }
        }
        let host = hostAlias
        let path = RemotePathCodec.join(segmentsSnapshot)
        let listingResult = await fetchListing(host, path, segmentsSnapshot)

        guard !Task.isCancelled, requestID == activeListRequestID, segmentsSnapshot == segments else { return }
        listingTask = nil

        isLoading = false
        syncHistoryFlags()

        switch listingResult {
        case .invalidFormat:
            errorMessage = "无法解析远端目录列表，请改用路径输入。"
            entries = []
            resolvedPWD = ""
        case .failure(let result):
            errorMessage = result.message
            entries = []
            resolvedPWD = ""
        case .success(let pwd, let parsed):
            resolvedPWD = pwd
            entries = parsed
            let costTask = Task.detached(priority: .utility) { RemoteListingCache<ListingCacheKey>.estimatedBytes(for: parsed, pwd: pwd) }
            let cost = await costTask.value
            guard !Task.isCancelled, requestID == activeListRequestID else { return }
            storeListingCache(segmentsSnapshot: segmentsSnapshot, pwd: pwd, entries: parsed, estimatedBytes: cost)
            await waitForDisplayedEntries()
        }
    }

    private func rebuildSortedEntries(clearDisplayed: Bool = false) {
        sortTask?.cancel()
        filterTask?.cancel()
        sortRevision &+= 1
        filterRevision &+= 1
        let revision = sortRevision
        let snapshot = entries
        let field = sortField
        let direction = sortDirection
        if snapshot.count < Self.backgroundProcessingThreshold {
            sortedEntries = Self.sorted(snapshot, field: field, direction: direction)
            sortTask = nil
            isProcessingEntries = false
            updateDisplayedEntries()
            return
        }
        // Changing only the sort must preserve visible rows and the current selection.
        if clearDisplayed {
            sortedEntries = []
            displayedEntries = []
        }
        isProcessingEntries = true
        let worker = Task.detached(priority: .userInitiated) {
            Self.sorted(snapshot, field: field, direction: direction)
        }
        sortTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.sortRevision == revision else { return }
            self.sortedEntries = result
            self.sortTask = nil
            self.isProcessingEntries = false
            self.updateDisplayedEntries()
        }
    }

    private nonisolated static func sorted(
        _ entries: [RemoteListingEntry], field: ListingSortField, direction: ListingSortDirection
    ) -> [RemoteListingEntry] {
        // A throwing comparator lets an obsolete sort release its snapshot promptly.
        do {
            return try entries.sorted { lhs, rhs in
                try Task.checkCancellation()
                if lhs.name == ".." || rhs.name == ".." { return lhs.name == ".." && rhs.name != ".." }
                let comparison: ComparisonResult
                switch field {
                case .name:
                    comparison = lhs.name.localizedStandardCompare(rhs.name)
                case .modified:
                    comparison = lhs.sortKey == rhs.sortKey
                        ? lhs.name.localizedStandardCompare(rhs.name)
                        : lhs.sortKey.localizedStandardCompare(rhs.sortKey)
                case .size:
                    let left = lhs.byteSize ?? 0
                    let right = rhs.byteSize ?? 0
                    comparison = left == right ? lhs.name.localizedStandardCompare(rhs.name)
                        : (left < right ? .orderedAscending : .orderedDescending)
                case .kind:
                    comparison = lhs.kindLabel == rhs.kindLabel
                        ? lhs.name.localizedStandardCompare(rhs.name)
                        : lhs.kindLabel.localizedStandardCompare(rhs.kindLabel)
                }
                return comparison == (direction == .ascending ? .orderedAscending : .orderedDescending)
            }
        } catch {
            return []
        }
    }

    private func updateDisplayedEntries(debounce: Bool = false) {
        filterTask?.cancel()
        filterRevision &+= 1
        let revision = filterRevision
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = sortedEntries
        if snapshot.count < Self.backgroundProcessingThreshold || query.isEmpty {
            displayedEntries = Self.filtered(snapshot, query: query)
            filterTask = nil
            isProcessingEntries = sortTask != nil
            return
        }
        isProcessingEntries = true
        let worker = Task.detached(priority: .userInitiated) {
            if debounce {
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return [RemoteListingEntry]() }
            }
            guard !Task.isCancelled else { return [] }
            return Self.filtered(snapshot, query: query)
        }
        filterTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.filterRevision == revision else { return }
            self.displayedEntries = result
            self.filterTask = nil
            self.isProcessingEntries = self.sortTask != nil
        }
    }

    private nonisolated static func filtered(_ entries: [RemoteListingEntry], query: String) -> [RemoteListingEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter { !Task.isCancelled && ($0.name == ".." || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    /// Wait until the current projection settles, including changes made while a worker was running.
    func waitForDisplayedEntries() async {
        while sortTask != nil || filterTask != nil {
            await sortTask?.value
            await filterTask?.value
            if Task.isCancelled { return }
        }
    }

    private func syncHistoryFlags() {
        canGoBack = !pastSegments.isEmpty
        canGoForward = !futureSegments.isEmpty
    }

}

final class RemoteListingClickTracker {
    private var lastClickedName: String?
    private var lastClickTime = Date.distantPast

    func registerClick(on name: String, at now: Date = Date(), interval: TimeInterval = 0.32) -> Bool {
        let isDoubleClick = lastClickedName == name
            && now.timeIntervalSince(lastClickTime) <= interval
        lastClickedName = name
        lastClickTime = now
        return isDoubleClick
    }
}
