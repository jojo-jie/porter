import AppKit
import Foundation
import PorterCore
import SwiftUI

extension RemoteDirectoryBrowserSheet {
    var displayedEntries: [RemoteListingEntry] { browser.displayedEntries }

    var listingsTable: some View {
        ZStack {
            if let err = browser.errorMessage {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange.opacity(0.9))
                    Text(RemoteConnectionIssue.classify(err).title)
                        .font(.headline)
                    Text(RemoteConnectionIssue.classify(err).guidance)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(err)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(5)
                        .help(err)
                    Button("重试连接") { Task { await browser.refreshList(force: true) } }
                        .buttonStyle(.bordered)
                        .disabled(browser.isLoading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(24)
            } else if let remoteSearchResults {
                searchResultsTable(remoteSearchResults)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    tableHeaderRow

                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(displayedEntries) { entry in
                                listingRow(entry)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .id(browser.currentLogicalPath)
                        .transaction { $0.disablesAnimations = true }
                    }
                    .porterOverlayScrollIndicators()
                }
                .disabled(browser.isLoading || isSearchingRemote)
            }

            if !browser.isLoading, !browser.isProcessingEntries, browser.errorMessage == nil, remoteSearchResults == nil, displayedEntries.isEmpty {
                ContentUnavailableView(
                    filterText.isEmpty ? "此目录为空" : "未找到匹配项目",
                    systemImage: filterText.isEmpty ? "folder" : "magnifyingglass",
                    description: Text(filterText.isEmpty ? "可在上方新建文件或文件夹，或使用此目录。" : "请尝试其他筛选关键词。")
                )
                .foregroundStyle(.secondary)
            }

            if browser.isLoading || (browser.isProcessingEntries && displayedEntries.isEmpty) {
                ZStack {
                    Color.porterCanvas.opacity(0.45)
                    ProgressView()
                        .controlSize(.regular)
                }
                .allowsHitTesting(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if isSearchingRemote {
                ZStack {
                    Color.porterCanvas.opacity(0.45)
                    ProgressView()
                        .controlSize(.regular)
                }
                .allowsHitTesting(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.porterSurface.opacity(0.45))
    }

    func searchResultsTable(_ results: [RemoteSearchResult]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("搜索结果")
                        .font(.system(.caption2).weight(.semibold))
                        .foregroundStyle(.tertiary)
                    Text(remoteSearchQuery ?? "")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Button("返回列表") {
                    clearRemoteSearchResults()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .porterPointingHandCursor()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(Color.porterSurface.opacity(0.9))

            if results.isEmpty {
                ContentUnavailableView(
                    "未找到匹配项目",
                    systemImage: "magnifyingglass",
                    description: Text("请尝试其他关键词，或缩小当前目录后重试。")
                )
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(results) { result in
                            Button {
                                openSearchResult(result)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .foregroundStyle(Color.porterAccent)
                                        .frame(width: 20)
                                    Text(result.path)
                                        .font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .porterPointingHandCursor()
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .porterOverlayScrollIndicators()
            }
        }
    }

    var tableHeaderRow: some View {
        HStack(spacing: 0) {
            sortableHeaderButton(.name)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortableHeaderButton(.modified)
                .frame(width: 130, alignment: .leading)
            sortableHeaderButton(.size)
                .frame(width: 72, alignment: .trailing)
            sortableHeaderButton(.kind)
                .padding(.leading, 10)
                .frame(width: 64, alignment: .leading)
            Text("操作")
                .frame(width: 148, alignment: .center)
        }
        .font(.system(.caption2).weight(.semibold))
        .foregroundStyle(.tertiary)
        .textCase(nil)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.porterSurface.opacity(0.9))
        .porterPointingHandCursor(false)
    }

    func sortableHeaderButton(_ field: ListingSortField) -> some View {
        Button {
            toggleSort(field)
        } label: {
            HStack(spacing: 3) {
                Text(field.title)
                if sortField == field {
                    Image(systemName: sortDirection == .ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.porterAccent)
                }
            }
            .frame(maxWidth: .infinity, alignment: field == .size ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("按\(field.title)排序")
        .porterPointingHandCursor()
    }

    func listingRow(_ entry: RemoteListingEntry) -> some View {
        let remotePath = browser.remotePath(for: entry)
        return RemoteListingRow(
            entry: entry,
            isSelected: selection.names.contains(entry.name),
            actionsDisabled: downloadTask != nil,
            isHovered: hoveredName == entry.name,
            isDownloading: downloadingNames.contains(entry.name),
            isEditing: remoteFileEditCoordinator.isBusy(host: browser.hostAlias, remotePath: remotePath, configPath: browser.configPath),
            isRenaming: renamingNames.contains(entry.name),
            isDeleting: deletingNames.contains(entry.name),
            showsEditAction: showsEditAction(for: entry),
            onRowTap: {
                handleListingRowTap(entry)
            },
            onHoverChange: { isHovering in
                withoutAnimation {
                    hoveredName = isHovering ? entry.name : (hoveredName == entry.name ? nil : hoveredName)
                }
            },
            onDownload: {
                chooseDestinationAndDownload(entry)
            },
            onEdit: {
                beginRemoteEdit(entry)
            },
            onRename: {
                beginRename(entry)
            },
            onDelete: {
                beginDelete(entry)
            }
        )
        .equatable()
        .contextMenu {
            listingContextMenu(for: entry)
        }
    }

    @ViewBuilder
    func listingContextMenu(for entry: RemoteListingEntry) -> some View {
        if entry.name == ".." {
            Button("打开上级目录") {
                navigateIntoListingEntry(entry)
            }
        } else {
            let remotePath = browser.remotePath(for: entry)
            if entry.navigable, entry.isDirectory {
                Button("打开") {
                    navigateIntoListingEntry(entry)
                }
            }

            Button("下载") {
                chooseDestinationAndDownload(entry)
            }
            .disabled(!canDownload(entry))

            if selection.names.contains(entry.name), selectedDownloadEntries.count > 1 {
                Button("下载选中的 \(selectedDownloadEntries.count) 项") {
                    chooseDestinationAndDownload(selectedDownloadEntries)
                }
                .disabled(!selectedDownloadEntries.allSatisfy(canDownload))
            }

            if showsEditAction(for: entry) {
                Button("编辑") {
                    beginRemoteEdit(entry)
                }
                .disabled(!canDownload(entry))

                Button("查看尾部") {
                    beginLogTail(entry)
                }
                .disabled(tailingNames.contains(entry.name) || !canDownload(entry))
            }

            Divider()

            Button("重命名") {
                beginRename(entry)
            }
            .disabled(!canDownload(entry))

            Button("删除", role: .destructive) {
                beginDelete(entry)
            }
            .disabled(!canDownload(entry))

            Divider()

            Button("复制远端路径") {
                copyRemotePath(remotePath)
            }

            Button("复制 SSH cd 命令") {
                copySSHCDCommand(remotePath: entry.isDirectory ? remotePath : currentDirectoryPathForActions)
            }

            if entry.isDirectory {
                Button("在终端打开此目录") {
                    openTerminal(at: remotePath)
                }
            }
        }
    }

    func showsEditAction(for entry: RemoteListingEntry) -> Bool {
        entry.name != ".." && !entry.isDirectory
    }

    var selectedDownloadEntries: [RemoteListingEntry] {
        displayedEntries.filter { $0.name != ".." && selection.names.contains($0.name) }
    }

    func canDownload(_ entry: RemoteListingEntry) -> Bool {
        entry.name != ".." && downloadTask == nil && !browser.isLoading && browser.errorMessage == nil
            && !downloadingNames.contains(entry.name) && !renamingNames.contains(entry.name)
            && !deletingNames.contains(entry.name)
            && !remoteFileEditCoordinator.isBusy(host: browser.hostAlias, remotePath: browser.remotePath(for: entry), configPath: browser.configPath)
    }

    func selectListingEntry(_ entry: RemoteListingEntry) {
        withoutAnimation {
            selectedName = entry.name
        }
    }

    func handleListingRowTap(_ entry: RemoteListingEntry) {
        let modifiers = NSEvent.modifierFlags
        let command = modifiers.contains(.command)
        let shift = modifiers.contains(.shift)
        withoutAnimation {
            selection.select(entry.name, orderedNames: displayedEntries.map(\.name), command: command, shift: shift)
        }
        if command || shift {
            rowClickTracker = RemoteListingClickTracker()
        } else if rowClickTracker.registerClick(on: entry.name, interval: NSEvent.doubleClickInterval) {
            navigateIntoListingEntry(entry)
        }
    }

    func navigateIntoListingEntry(_ entry: RemoteListingEntry) {
        guard !browser.isLoading else { return }
        withoutAnimation {
            selectedName = entry.name
        }
        if entry.name == ".." {
            browser.goToParent()
        } else if entry.navigable, entry.isDirectory {
            browser.openEntry(entry)
        }
    }
}
