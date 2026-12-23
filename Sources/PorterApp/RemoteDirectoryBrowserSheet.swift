import AppKit
import Foundation
import PorterCore
import SwiftUI

struct RemoteDirectoryBrowserSheet: View {
    @EnvironmentObject var downloadPreferences: DownloadPreferencesStore
    @EnvironmentObject var remoteFileEditCoordinator: RemoteFileEditCoordinator
    @EnvironmentObject var remoteBookmarkStore: RemoteBookmarkStore
    @EnvironmentObject var terminalPreferences: TerminalPreferencesStore
    @EnvironmentObject var transferHistory: TransferHistoryStore
    @ObservedObject var browser: RemoteDirectoryBrowserModel
    @Binding var boundPath: String
    let onDismiss: () -> Void

    struct RenamePrompt: Identifiable {
        let id = UUID()
        let entry: RemoteListingEntry
    }

    struct DeleteConfirmation: Identifiable {
        let id = UUID()
        let entry: RemoteListingEntry
    }

    struct NewItemPrompt: Identifiable {
        let id = UUID()
        let kind: RemoteItemMutationService.NewItemKind
    }

    struct LogTailPreview: Identifiable {
        let id = UUID()
        let fileName: String
        let remotePath: String
        let content: String
    }

    typealias ListingSortField = RemoteDirectoryBrowserModel.ListingSortField
    typealias ListingSortDirection = RemoteDirectoryBrowserModel.ListingSortDirection

    var filterText: String {
        get { browser.filterText }
        nonmutating set { browser.filterText = newValue }
    }
    var sortField: ListingSortField {
        get { browser.sortField }
        nonmutating set { browser.sortField = newValue }
    }
    var sortDirection: ListingSortDirection {
        get { browser.sortDirection }
        nonmutating set { browser.sortDirection = newValue }
    }

    @State var selection = RemoteDirectorySelection()
    var selectedName: String? {
        get { selection.anchor }
        nonmutating set {
            selection = RemoteDirectorySelection()
            if let newValue { selection.select(newValue, orderedNames: [newValue]) }
        }
    }
    @State var listRefreshSpin = 0
    @State var hoveredName: String?
    @State var rowClickTracker = RemoteListingClickTracker()
    @State var downloadingPaths: Set<String> = []
    @State var downloadTask: Task<Void, Never>?
    @State var downloadProgress: SFTPTransferProgress?
    @State var downloadBatchID = UUID()
    @State var downloadItemIndex = 0
    @State var downloadItemCount = 0
    @State var downloadRoute: DownloadRoute?
    @State var downloadCompletedCount = 0
    @State var downloadCancelledCount = 0
    @State var stoppingDownload = false
    @State var failedDownloads: [BrowserDownloadRequest] = []
    @State var downloadFailureMessages: [String] = []
    @State var showingDownloadErrors = false
    var downloadingNames: Set<String> {
        Set(browser.entries.filter { downloadingPaths.contains(browser.remotePath(for: $0)) }.map(\.name))
    }
    @State var tailingNames: Set<String> = []
    @State var renamingNames: Set<String> = []
    @State var deletingNames: Set<String> = []
    @State var footerStatusMessage: String?
    @State var diskSpaceStatus: String?
    @State var isRefreshingDiskSpace = false
    @State var remoteSearchResults: [RemoteSearchResult]?
    @State var remoteSearchQuery: String?
    @State var isSearchingRemote = false
    @State var remoteSearchTask: Task<Void, Never>?
    @State var searchRequestID = UUID()
    @State var diskSpaceRequestID = UUID()
    @State var lastDownloadedURL: URL?
    @State var logTailPreview: LogTailPreview?
    @State var pendingRenamePrompt: RenamePrompt?
    @State var pendingDeleteConfirmation: DeleteConfirmation?
    @State var pendingNewItemPrompt: NewItemPrompt?
    @State var renameDraftName = ""
    @State var newItemDraftName = ""
    /// Inline validation under the rename field (non-nil → red caption).
    @State var renamePromptErrorText: String?
    @State var newItemPromptErrorText: String?
    @State var renameCardShakePhase: CGFloat = 0
    @State var newItemCardShakePhase: CGFloat = 0
    @State var isCreatingNewItem = false
    @FocusState var isFilterFocused: Bool
    @FocusState var isRenamePromptFocused: Bool
    @FocusState var isNewItemPromptFocused: Bool

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                sheetHeader

                Rectangle()
                    .fill(Color.porterBorder)
                    .frame(height: 1)

                navigationBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.porterSurface.opacity(0.35))

                filterBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.porterCanvas)

                listingsTable
                    .frame(minHeight: 220)

                Rectangle()
                    .fill(Color.porterBorder)
                    .frame(height: 1)

                downloadStatusBar
                footerBar
            }
            .disabled(pendingRenamePrompt != nil || pendingDeleteConfirmation != nil || pendingNewItemPrompt != nil || logTailPreview != nil)

            if let pendingRenamePrompt {
                renamePromptOverlay(pendingRenamePrompt)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

            if let pendingDeleteConfirmation {
                deleteConfirmationOverlay(pendingDeleteConfirmation)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

            if let pendingNewItemPrompt {
                newItemPromptOverlay(pendingNewItemPrompt)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

            if let logTailPreview {
                logTailPreviewOverlay(logTailPreview)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .frame(width: 740, height: 560)
        .background(Color.porterCanvas)
        .animation(.easeOut(duration: 0.16), value: pendingRenamePrompt?.id)
        .animation(.easeOut(duration: 0.16), value: pendingDeleteConfirmation?.id)
        .animation(.easeOut(duration: 0.16), value: pendingNewItemPrompt?.id)
        .onReceive(NotificationCenter.default.publisher(for: .porterRemoteEditSyncFailed)) { notification in
            let name = notification.userInfo?["fileName"] as? String ?? "文件"
            let detail = notification.userInfo?["message"] as? String ?? "上传失败"
            footerStatusMessage = "编辑同步失败：\(name)\n\(detail)"
        }
        .onReceive(NotificationCenter.default.publisher(for: .porterRemoteEditSyncSucceeded)) { notification in
            let detail = notification.userInfo?["message"] as? String
            footerStatusMessage = detail ?? "已同步到远端"
        }
        .task {
            await browser.refreshList()
        }
        .task(id: browser.segments) {
            await refreshDiskSpace()
        }
        .onDisappear {
            browser.cancelListing()
            downloadTask?.cancel()
            downloadBatchID = UUID()
            clearRemoteSearchResults()
            diskSpaceRequestID = UUID()
        }
        .onChange(of: browser.segments) { _, _ in
            filterText = ""
            selectedName = nil
            clearRemoteSearchResults()
            hoveredName = nil
            rowClickTracker = RemoteListingClickTracker()
            footerStatusMessage = nil
        }
        .onChange(of: browser.displayedEntries) { _, entries in
            selection.retain(Set(entries.map(\.name)))
        }
        .onChange(of: pendingRenamePrompt?.id) { _, _ in
            renamePromptErrorText = nil
            renameCardShakePhase = 0
        }
        .onChange(of: pendingNewItemPrompt?.id) { _, _ in
            newItemPromptErrorText = nil
            newItemCardShakePhase = 0
        }
    }
    func withoutAnimation(_ updates: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }

    func beginRemoteEdit(_ entry: RemoteListingEntry) {
        guard showsEditAction(for: entry) else { return }
        let remotePath = browser.remotePath(for: entry)
        guard !downloadingNames.contains(entry.name),
              !renamingNames.contains(entry.name),
              !deletingNames.contains(entry.name),
              !remoteFileEditCoordinator.isBusy(host: browser.hostAlias, remotePath: remotePath, configPath: browser.configPath)
        else { return }

        footerStatusMessage = "正在准备编辑：\(entry.name)…"

        Task {
            let result = await remoteFileEditCoordinator.beginEdit(
                host: browser.hostAlias,
                remotePath: remotePath,
                fileName: entry.name,
                configPath: browser.configPath
            )
            footerStatusMessage = result
        }
    }

    func performRemoteSearch() {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            footerStatusMessage = "请输入搜索关键词。"
            return
        }
        guard !isSearchingRemote else { return }

        isSearchingRemote = true
        remoteSearchResults = nil
        remoteSearchQuery = query
        footerStatusMessage = "正在远端搜索：\(query)…"

        let host = browser.hostAlias
        let directory = currentDirectoryPathForActions
        let requestID = UUID()
        searchRequestID = requestID
        let segments = browser.segments
        remoteSearchTask = Task {
            let result = await RemoteSearchService.search(host: host, directory: directory, query: query, configPath: browser.configPath)
            guard !Task.isCancelled, searchRequestID == requestID, browser.segments == segments else { return }
            remoteSearchTask = nil
            isSearchingRemote = false
            footerStatusMessage = result.message
            remoteSearchResults = result.value ?? []
        }
    }

    func clearRemoteSearchResults() {
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        searchRequestID = UUID()
        isSearchingRemote = false
        remoteSearchResults = nil
        remoteSearchQuery = nil
    }

    func openSearchResult(_ result: RemoteSearchResult) {
        let resolved = RemotePathCodec.resolve(result.path, against: browser.segments)
        let target = RemotePathCodec.parent(of: resolved) ?? resolved
        withoutAnimation {
            selectedName = resolved.last
        }
        browser.replacePathAndReload(target)
    }

    func revealLastDownloadInFinder() {
        guard let lastDownloadedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastDownloadedURL])
    }

    func beginLogTail(_ entry: RemoteListingEntry) {
        guard showsEditAction(for: entry), !tailingNames.contains(entry.name) else { return }
        let remotePath = browser.remotePath(for: entry)
        guard !remoteFileEditCoordinator.isBusy(host: browser.hostAlias, remotePath: remotePath, configPath: browser.configPath) else { return }

        tailingNames.insert(entry.name)
        footerStatusMessage = "正在读取尾部：\(entry.name)…"

        Task {
            let result = await RemoteLogTailService.tail(
                host: browser.hostAlias,
                remotePath: remotePath,
                configPath: browser.configPath
            )
            tailingNames.remove(entry.name)
            footerStatusMessage = result.message
            if let content = result.value {
                logTailPreview = LogTailPreview(
                    fileName: entry.name,
                    remotePath: remotePath,
                    content: content.isEmpty ? "（文件尾部为空）" : content
                )
            }
        }
    }

    func closeLogTailPreview() {
        logTailPreview = nil
    }

    func refreshDiskSpace() async {
        let requestID = UUID()
        diskSpaceRequestID = requestID
        let segments = browser.segments
        diskSpaceStatus = nil
        isRefreshingDiskSpace = true
        // Let rapid navigation settle before launching another SSH process.
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        let result = await RemoteDiskSpaceCache.shared.fetch(
            .init(configPath: browser.configPath, host: browser.hostAlias, directory: browser.currentLogicalPath)
        )
        guard !Task.isCancelled, diskSpaceRequestID == requestID, browser.segments == segments else { return }
        isRefreshingDiskSpace = false
        diskSpaceStatus = result.value
    }

    var currentDirectoryPathForActions: String {
        browser.resolvedPWD.isEmpty ? browser.currentLogicalPath : browser.resolvedPWD
    }

    func copyToPasteboard(_ value: String, statusMessage: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        footerStatusMessage = statusMessage
    }

    func copyRemotePath(_ path: String) {
        copyToPasteboard(path, statusMessage: "已复制远端路径：\(path)")
    }

    func copySSHCDCommand(remotePath: String) {
        let command = PorterSSHInteractiveCommand.localShellInvocation(
            hostAlias: browser.hostAlias,
            remotePath: remotePath
        )
        copyToPasteboard(command, statusMessage: "已复制 SSH cd 命令。")
    }

    func openTerminal(at remotePath: String) {
        let command = PorterSSHInteractiveCommand.localShellInvocation(
            hostAlias: browser.hostAlias,
            remotePath: remotePath
        )
        footerStatusMessage = "正在打开终端：\(remotePath)"

        Task { @MainActor in
            switch await ExternalTerminalLauncher.openSSHSession(
                app: terminalPreferences.selectedApp,
                command: command,
                hostLabel: browser.hostAlias
            ) {
            case .success(let statusMessage):
                footerStatusMessage = statusMessage ?? "已在终端打开：\(remotePath)"
            case .failed(let message):
                footerStatusMessage = "无法打开终端：\(message)"
                ExternalTerminalLauncher.showFailureAlert(message)
            }
        }
    }

    func openTerminalForCurrentDirectory() {
        openTerminal(at: currentDirectoryPathForActions)
    }

    func toggleSort(_ field: ListingSortField) {
        if sortField == field {
            sortDirection = sortDirection.toggled
        } else {
            sortField = field
            sortDirection = .ascending
        }
    }

    func beginNewItem(_ kind: RemoteItemMutationService.NewItemKind) {
        guard canMutateCurrentDirectory else { return }
        newItemDraftName = ""
        newItemPromptErrorText = nil
        newItemCardShakePhase = 0
        pendingNewItemPrompt = NewItemPrompt(kind: kind)
    }

    func continueNewItemPrompt(_ prompt: NewItemPrompt) {
        if let issue = RemoteFileNameValidation.validatePortableFileName(newItemDraftName) {
            presentNewItemValidationFailure(renameValidationMessage(for: issue))
            return
        }
        let name = newItemDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        newItemPromptErrorText = nil
        pendingNewItemPrompt = nil
        newItemDraftName = ""
        performCreateNewItem(name: name, kind: prompt.kind)
    }

    func presentNewItemValidationFailure(_ message: String) {
        newItemPromptErrorText = message
        triggerNewItemCardShake()
        footerStatusMessage = nil
    }

    func triggerNewItemCardShake() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            newItemCardShakePhase = 0
        }
        withAnimation(.easeOut(duration: 0.42)) {
            newItemCardShakePhase = 1
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.44))
            var done = Transaction()
            done.disablesAnimations = true
            withTransaction(done) {
                newItemCardShakePhase = 0
            }
        }
    }

    func cancelNewItemPrompt() {
        pendingNewItemPrompt = nil
        newItemDraftName = ""
        newItemPromptErrorText = nil
    }

    func performCreateNewItem(name: String, kind: RemoteItemMutationService.NewItemKind) {
        guard canMutateCurrentDirectory else { return }
        let directorySegments = browser.segments
        let remotePath = browser.remotePathInCurrentDirectory(named: name)
        let host = browser.hostAlias

        isCreatingNewItem = true
        footerStatusMessage = "正在新建\(kind.label)：\(name)…"

        Task {
            let result = await RemoteItemMutationService.createItem(
                host: host,
                remotePath: remotePath,
                kind: kind,
                name: name
            )
            isCreatingNewItem = false
            footerStatusMessage = result.message
            if result.succeeded {
                browser.invalidateListingCache(for: directorySegments)
                guard browser.segments == directorySegments else { return }
                selectedName = name
                await browser.refreshList(force: true)
            }
        }
    }

    func beginRename(_ entry: RemoteListingEntry) {
        let remotePath = browser.remotePath(for: entry)
        if let blockMessage = remoteFileEditCoordinator.remoteMutationBlockMessage(
            host: browser.hostAlias,
            remotePath: remotePath,
            fileName: entry.name,
            configPath: browser.configPath
        ) {
            footerStatusMessage = blockMessage
            return
        }

        guard !renamingNames.contains(entry.name),
              !downloadingNames.contains(entry.name),
              !deletingNames.contains(entry.name)
        else { return }

        renameDraftName = entry.name
        renamePromptErrorText = nil
        renameCardShakePhase = 0
        pendingRenamePrompt = RenamePrompt(entry: entry)
    }

    func continueRenamePrompt(_ prompt: RenamePrompt) {
        if let issue = RemoteFileNameValidation.validatePortableFileName(renameDraftName) {
            presentRenameValidationFailure(renameValidationMessage(for: issue))
            return
        }
        let newName = renameDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newName != prompt.entry.name else {
            presentRenameValidationFailure("请输入与当前名称不同的名称。")
            return
        }

        renamePromptErrorText = nil
        pendingRenamePrompt = nil
        renameDraftName = ""
        performRename(prompt.entry, to: newName)
    }

    func renameValidationMessage(for issue: RemoteFileNameValidation.Issue) -> String {
        switch issue {
        case .empty:
            return "名称不能为空。"
        case .hasInvisibleEdgeWhitespace:
            return "名称首尾不能含有空白或换行（不可见字符在 Windows / SMB 上易出问题）。"
        case .reservedAlias:
            return "不能使用名称「.」或「..」。"
        case .forbiddenCharacterOrControl:
            return "名称不能含有 / \\ : * ? \" < > | 以及控制字符；亦不可含路径分隔符（跨平台与安全限制）。"
        case .trailingPeriodDisallowedOnWindows:
            return "名称不能以英文句点「.」结尾（Windows / SMB 不兼容）。"
        case .windowsReservedDeviceName:
            return "该名称与 Windows 保留设备名冲突（如 CON、NUL、COM1 等），请改用其他名称。"
        case .utf8TooLong(let limit):
            return "名称过长（单段至多 \(limit) 字节 UTF-8，兼容常见 Linux / macOS / Windows 限制）。"
        }
    }

    func presentRenameValidationFailure(_ message: String) {
        renamePromptErrorText = message
        triggerRenameCardShake()
        footerStatusMessage = nil
    }

    func triggerRenameCardShake() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            renameCardShakePhase = 0
        }
        withAnimation(.easeOut(duration: 0.42)) {
            renameCardShakePhase = 1
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.44))
            var done = Transaction()
            done.disablesAnimations = true
            withTransaction(done) {
                renameCardShakePhase = 0
            }
        }
    }

    func cancelRenamePrompt() {
        pendingRenamePrompt = nil
        renameDraftName = ""
        renamePromptErrorText = nil
    }

    func performRename(_ entry: RemoteListingEntry, to newName: String) {
        guard canMutateCurrentDirectory else { return }
        if let message = remoteFileEditCoordinator.remoteMutationBlockMessage(
            host: browser.hostAlias, remotePath: browser.remotePath(for: entry),
            fileName: entry.name, configPath: browser.configPath
        ) {
            footerStatusMessage = message
            return
        }
        let directorySegments = browser.segments
        let oldPath = browser.remotePath(for: entry)
        let newPath = browser.remotePathInCurrentDirectory(named: newName)
        let host = browser.hostAlias

        renamingNames.insert(entry.name)
        footerStatusMessage = "正在重命名：\(entry.name)…"

        Task {
            let result = await RemoteItemMutationService.renameItem(
                host: host,
                oldPath: oldPath,
                newPath: newPath,
                oldName: entry.name,
                newName: newName
            )
            renamingNames.remove(entry.name)
            footerStatusMessage = result.message
            if result.succeeded {
                browser.invalidateListingCache(for: directorySegments)
                guard browser.segments == directorySegments else { return }
                selection.replace(entry.name, with: newName)
                await browser.refreshList(force: true)
            }
        }
    }

    func beginDelete(_ entry: RemoteListingEntry) {
        let remotePath = browser.remotePath(for: entry)
        if let blockMessage = remoteFileEditCoordinator.remoteMutationBlockMessage(
            host: browser.hostAlias,
            remotePath: remotePath,
            fileName: entry.name,
            configPath: browser.configPath
        ) {
            footerStatusMessage = blockMessage
            return
        }

        guard !deletingNames.contains(entry.name),
              !downloadingNames.contains(entry.name),
              !renamingNames.contains(entry.name)
        else { return }
        pendingDeleteConfirmation = DeleteConfirmation(entry: entry)
    }

    func confirmDelete(_ confirmation: DeleteConfirmation) {
        pendingDeleteConfirmation = nil
        performDelete(confirmation.entry)
    }

    func cancelDeleteConfirmation() {
        pendingDeleteConfirmation = nil
    }

    func performDelete(_ entry: RemoteListingEntry) {
        guard canMutateCurrentDirectory else { return }
        if let message = remoteFileEditCoordinator.remoteMutationBlockMessage(
            host: browser.hostAlias, remotePath: browser.remotePath(for: entry),
            fileName: entry.name, configPath: browser.configPath
        ) {
            footerStatusMessage = message
            return
        }
        let directorySegments = browser.segments
        let path = browser.remotePath(for: entry)
        let host = browser.hostAlias
        let name = entry.name

        deletingNames.insert(name)
        footerStatusMessage = "正在删除：\(name)…"

        Task {
            let result = await RemoteItemMutationService.deleteItem(
                host: host,
                remotePath: path,
                isDirectory: entry.isDirectory,
                name: name
            )
            deletingNames.remove(name)
            footerStatusMessage = result.message
            if result.succeeded {
                browser.invalidateListingCache(for: directorySegments)
                guard browser.segments == directorySegments else { return }
                selection.replace(name, with: nil)
                await browser.refreshList(force: true)
            }
        }
    }
}
