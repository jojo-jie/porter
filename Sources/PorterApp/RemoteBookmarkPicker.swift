import SwiftUI

/// Navigation is the default action; bookmark removal is only exposed in management mode.
struct RemoteBookmarkPicker: View {
    let hostAlias: String
    let currentPath: String
    let canBookmarkCurrentPath: Bool
    let bookmarks: [RemoteBookmark]
    let onSelect: (String) -> Void
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void
    let onRename: (String, String) -> Void
    let onRestore: (RemoteBookmark) -> Void
    var favoritesBar = false
    var selectionHint = "点击目录跳转，再点「使用此目录」设为上传位置。"

    @State private var isPresented = false
    @State private var isManaging = false
    @State private var lastRemovedBookmark: RemoteBookmark?
    @State private var editingBookmark: RemoteBookmark?
    @State private var editedName = ""

    private var isCurrentBookmarked: Bool { bookmarks.contains { $0.path == currentPath } }

    var body: some View {
        Button {
            isManaging = false
            editingBookmark = nil
            lastRemovedBookmark = nil
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "bookmark")
                Text(favoritesBar ? "常用目录" : "书签")
                    .font(.system(.callout).weight(.medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(Color.porterAccent)
            .padding(.horizontal, 10)
            .frame(height: favoritesBar ? 46 : 34)
            .background(Color.porterSurface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.porterBorder, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("查看和管理这台主机的目录书签")
        .accessibilityLabel("目录书签，\(bookmarks.count) 个")
        .porterPointingHandCursor()
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            panel
        }
        .onChange(of: hostAlias) { _, _ in
            isPresented = false
            editingBookmark = nil
            lastRemovedBookmark = nil
        }
    }

    private func saveName(for bookmark: RemoteBookmark) {
        onRename(bookmark.path, editedName)
        editingBookmark = nil
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("目录书签")
                        .font(.system(size: 15, weight: .semibold))
                    Text(hostAlias)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Button(isManaging ? "完成" : "管理") {
                    isManaging.toggle()
                    editingBookmark = nil
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.porterAccent)
                .disabled(bookmarks.isEmpty && !isManaging)
                .porterPointingHandCursor(!bookmarks.isEmpty || isManaging)
            }
            .padding(16)

            if canBookmarkCurrentPath {
                HStack(spacing: 12) {
                    Image(systemName: isCurrentBookmarked ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(Color.porterAccent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前目录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(currentPath)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(currentPath)
                    }
                    Spacer(minLength: 4)
                    if isCurrentBookmarked {
                        Label("已收藏", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    } else {
                        Button("收藏") { onAdd(currentPath) }
                            .buttonStyle(.bordered)
                            .tint(Color.porterAccent)
                            .controlSize(.small)
                            .porterPointingHandCursor()
                    }
                }
                .padding(12)
                .background(Color.porterAccent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }

            if let bookmark = editingBookmark {
                VStack(alignment: .leading, spacing: 8) {
                    Text("书签名称").font(.caption).foregroundStyle(.secondary)
                    TextField(bookmark.displayName, text: $editedName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { saveName(for: bookmark) }
                        .accessibilityLabel("书签自定义名称")
                    HStack {
                        Text("留空使用文件夹名").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("取消") { editingBookmark = nil }
                        Button("保存") { saveName(for: bookmark) }
                            .tint(Color.porterAccent)
                    }
                    .controlSize(.small)
                }
                .padding(12)
            }
            Divider()

            if bookmarks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("还没有目录书签")
                        .font(.callout.weight(.medium))
                    Text(canBookmarkCurrentPath ? "收藏当前目录，下次可直接跳转。" : "进入一个目录后，即可将它收藏。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(bookmarks) { bookmark in
                            RemoteBookmarkRow(
                                bookmark: bookmark,
                                isCurrent: canBookmarkCurrentPath && bookmark.path == currentPath,
                                isManaging: isManaging,
                                onRename: {
                                    editingBookmark = bookmark
                                    editedName = bookmark.name ?? ""
                                },
                                onSelect: {
                                    isPresented = false
                                    if bookmark.path != currentPath || !canBookmarkCurrentPath { onSelect(bookmark.path) }
                                },
                                onRemove: {
                                    onRemove(bookmark.path)
                                    lastRemovedBookmark = bookmark
                                    if editingBookmark?.path == bookmark.path { editingBookmark = nil }
                                }
                            )
                        }
                    }
                    .padding(8)
                }
                .frame(height: min(CGFloat(bookmarks.count) * 58 + 16, 300))
            }

            Divider()
            HStack(spacing: 8) {
                if let removed = lastRemovedBookmark {
                    Text("已移除书签")
                    Spacer()
                    Button("撤销") {
                        onRestore(removed)
                        lastRemovedBookmark = nil
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.porterAccent)
                    .porterPointingHandCursor()
                } else {
                    Text(isManaging ? "可修改名称；移除书签不会删除远端文件。" : selectionHint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 360)
        .background(Color.porterSurface)
        .tint(Color.porterAccent)
    }
}

private struct RemoteBookmarkRow: View {
    let bookmark: RemoteBookmark
    private var path: String { bookmark.path }
    let isCurrent: Bool
    let isManaging: Bool
    let onRename: () -> Void
    let onSelect: () -> Void
    let onRemove: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .font(.system(size: 16))
                        .foregroundStyle(Color.porterAccent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bookmark.displayName)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(path)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if isCurrent {
                        Text("当前")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 10)
                .padding(.vertical, 9)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(path)
            .accessibilityLabel("打开书签：\(path)\(isCurrent ? "，当前目录" : "")")
            .porterPointingHandCursor()

            if isManaging {
                Button(action: onRename) {
                    Image(systemName: "pencil")
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("修改书签名称")
                .accessibilityLabel("修改书签名称：\(bookmark.displayName)")
                .porterPointingHandCursor()
                Button(action: onRemove) {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("移除书签，不删除远端文件")
                .accessibilityLabel("移除书签：\(path)")
                .porterPointingHandCursor()
                .padding(.trailing, 6)
            }
        }
        .background(
            isHovered || isCurrent ? Color.porterSidebarRowHighlight : Color.clear,
            in: RoundedRectangle(cornerRadius: 9)
        )
        .onHover { isHovered = $0 }
    }
}
