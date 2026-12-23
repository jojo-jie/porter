import SwiftUI

/// Bookmarks select the upload destination directly, without opening remote browsing.
struct RemoteFavoriteDirectories: View {
    let hostAlias: String
    let currentPath: String
    @ObservedObject var store: RemoteBookmarkStore
    let onSelect: (String) -> Void

    var body: some View {
        let bookmarks = store.entries(for: hostAlias)
        HStack(spacing: 10) {
            RemoteBookmarkPicker(
                hostAlias: hostAlias,
                currentPath: currentPath,
                canBookmarkCurrentPath: !currentPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                bookmarks: bookmarks,
                onSelect: onSelect,
                onAdd: { store.add($0, for: hostAlias) },
                onRemove: { store.remove($0, for: hostAlias) },
                onRename: { store.rename($0, name: $1, for: hostAlias) },
                onRestore: { store.restore($0, for: hostAlias) },
                favoritesBar: true,
                selectionHint: "点击常用目录，直接设为当前上传位置。"
            )
            if bookmarks.isEmpty {
                Text("收藏常用上传目录，下次直接选择。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(bookmarks) { bookmark in
                                FavoriteDirectoryButton(bookmark: bookmark, selected: bookmark.path == currentPath) {
                                    onSelect(bookmark.path)
                                }
                                .id(bookmark.path)
                            }
                        }
                    }
                    .onChange(of: currentPath, initial: true) { _, path in
                        if bookmarks.contains(where: { $0.path == path }) {
                            proxy.scrollTo(path)
                        }
                    }
                    .onChange(of: bookmarks.map(\.id)) { _, paths in
                        if paths.contains(currentPath) { proxy.scrollTo(currentPath) }
                        else if let first = paths.first { proxy.scrollTo(first, anchor: .leading) }
                    }
                }
            }
        }
    }
}

private struct FavoriteDirectoryButton: View {
    let bookmark: RemoteBookmark
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: selected ? "folder.fill" : "folder")
                    .font(.system(size: 15))
                    .foregroundStyle(selected ? Color.porterAccent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookmark.displayName)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(bookmark.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.porterAccent)
                }
            }
            .padding(.horizontal, 12)
            .frame(width: 216, height: 46)
            .background(selected ? Color.porterAccent.opacity(0.07) :
                Color.porterSidebarRowHighlight.opacity(hovering ? 0.65 : 0), in: shape)
            .background(Color.porterSurface, in: shape)
            .overlay(shape.strokeBorder(selected ? Color.porterAccent.opacity(0.55) : Color.porterBorder, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(bookmark.path)
        .accessibilityLabel("使用常用目录：\(bookmark.displayName)，\(bookmark.path)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .porterPointingHandCursor()
    }
}
