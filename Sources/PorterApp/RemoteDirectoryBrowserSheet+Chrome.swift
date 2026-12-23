import AppKit
import Foundation
import PorterCore
import SwiftUI

extension RemoteDirectoryBrowserSheet {
    var sheetHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(Color.porterAccent)
                .frame(width: 42, height: 42)
                .background(Color.porterAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text("远端文件")
                    .font(.system(size: 20, weight: .semibold))
                HStack(spacing: 6) {
                    Text(browser.hostAlias)
                        .font(.system(.caption, design: .monospaced))
                    Text("·")
                    Text("浏览并选择目录")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.porterSurface, in: Circle())
                    .overlay(Circle().strokeBorder(Color.porterBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭远端浏览器")
            .porterPointingHandCursor()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    var navigationBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                Button {
                    browser.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 28, height: 30)
                }
                .buttonStyle(.borderless)
                .disabled(!browser.canGoBack || browser.isLoading)
                .help("后退")
                .porterPointingHandCursor(browser.canGoBack && !browser.isLoading)

                Button {
                    browser.goForward()
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 28, height: 30)
                }
                .buttonStyle(.borderless)
                .disabled(!browser.canGoForward || browser.isLoading)
                .help("前进")
                .porterPointingHandCursor(browser.canGoForward && !browser.isLoading)
            }
            .foregroundStyle(.primary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.porterAccent)
                        .imageScale(.small)
                    ForEach(Array(browser.segments.enumerated()), id: \.offset) { index, segment in
                        if index > 0 {
                            Image(systemName: "chevron.compact.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            browser.goToBreadcrumb(index: index)
                        } label: {
                            Text(displaySegment(segment, isFirst: index == 0))
                                .font(.system(.subheadline, design: .monospaced))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(index == browser.segments.count - 1 ? Color.primary : Color.porterAccent)
                        .disabled(browser.isLoading)
                        .porterPointingHandCursor(!browser.isLoading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Color.porterSurface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.porterBorder, lineWidth: 1))

            bookmarkMenu
        }
    }

    var bookmarkMenu: some View {
        RemoteBookmarkPicker(
            hostAlias: browser.hostAlias,
            currentPath: currentDirectoryPathForActions,
            canBookmarkCurrentPath: !browser.isLoading && browser.errorMessage == nil && !browser.resolvedPWD.isEmpty,
            bookmarks: remoteBookmarkStore.entries(for: browser.hostAlias),
            onSelect: { path in
                withoutAnimation { selectedName = nil }
                browser.openPathFromCurrentDirectory(path)
            },
            onAdd: { path in
                remoteBookmarkStore.add(path, for: browser.hostAlias)
                footerStatusMessage = "已收藏目录：\(path)"
            },
            onRemove: { path in
                remoteBookmarkStore.remove(path, for: browser.hostAlias)
                footerStatusMessage = "已移除书签：\(path)"
            },
            onRename: { path, name in
                remoteBookmarkStore.rename(path, name: name, for: browser.hostAlias)
            },
            onRestore: { bookmark in
                remoteBookmarkStore.restore(bookmark, for: browser.hostAlias)
            }
        )
        .disabled(browser.isLoading)
    }

    func displaySegment(_ segment: String, isFirst: Bool) -> String {
        if isFirst, segment == "/" { return "/" }
        if isFirst, segment == "~" { return "~" }
        return segment
    }
}
