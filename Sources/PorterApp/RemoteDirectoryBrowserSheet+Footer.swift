import AppKit
import Foundation
import PorterCore
import SwiftUI

extension RemoteDirectoryBrowserSheet {
    var footerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(browser.isLoading ? "正在加载目录…" : "当前目录 · \(max(0, browser.entries.count - (browser.entries.first?.name == ".." ? 1 : 0))) 项")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
                Text(browser.resolvedPWD.isEmpty ? browser.currentLogicalPath : browser.resolvedPWD)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                    if isRefreshingDiskSpace {
                        Text("正在读取磁盘空间…")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(diskSpaceStatus ?? "磁盘空间不可用")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }

                if let footerStatusMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(footerStatusMessage)
                            .help(footerStatusMessage)
                            .font(.caption)
                            .foregroundStyle(footerStatusMessage.contains("失败") ? Color.red.opacity(0.9) : Color.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        if lastDownloadedURL != nil {
                            Button("在 Finder 中显示") {
                                revealLastDownloadInFinder()
                            }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.porterAccent)
                            .porterPointingHandCursor()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                openTerminalForCurrentDirectory()
            } label: {
                Image(systemName: "terminal")
                    .imageScale(.medium)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(Color.porterSurface.opacity(0.9))
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.porterBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.porterAccent)
            .help("在终端打开当前目录")
            .accessibilityLabel("在终端打开当前目录")
            .disabled(browser.isLoading || browser.errorMessage != nil)
            .porterPointingHandCursor(!browser.isLoading && browser.errorMessage == nil)

            Button("取消", role: .cancel) {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)
            .porterPointingHandCursor()

            Button("使用此目录") {
                let choice = browser.resolvedPWD.isEmpty ? browser.currentLogicalPath : browser.resolvedPWD
                boundPath = choice
                onDismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(Color.porterAccent)
            .disabled(browser.isLoading || browser.errorMessage != nil)
            .porterPointingHandCursor(!browser.isLoading && browser.errorMessage == nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(Color.porterSurface.opacity(0.65))
    }
}
