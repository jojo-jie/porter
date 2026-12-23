import AppKit
import PorterCore
import SwiftUI

struct BrowserDownloadRequest: Sendable {
    let host: String
    let configPath: String?
    let entry: RemoteListingEntry
    let remotePath: String
    let destination: URL
}

extension RemoteDirectoryBrowserSheet {
    func chooseDestinationAndDownload(_ entry: RemoteListingEntry) {
        chooseDestinationAndDownload([entry])
    }

    func chooseDestinationAndDownload(_ entries: [RemoteListingEntry]) {
        guard downloadTask == nil, !entries.isEmpty, entries.allSatisfy(canDownload) else { return }
        let host = browser.hostAlias
        let configPath = browser.configPath
        let snapshots = entries.map { ($0, browser.remotePath(for: $0)) }
        let destination: URL
        if let directory = downloadPreferences.resolvedDirectoryURL {
            destination = directory
        } else {
            let panel = NSOpenPanel()
            panel.title = "选择下载保存目录"
            panel.prompt = "下载到此目录"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            destination = chosen
        }
        startDownloads(snapshots.map {
            BrowserDownloadRequest(host: host, configPath: configPath, entry: $0.0, remotePath: $0.1, destination: destination)
        })
    }

    func startDownloads(_ requests: [BrowserDownloadRequest]) {
        guard downloadTask == nil, !requests.isEmpty else { return }
        let batchID = UUID()
        downloadBatchID = batchID
        failedDownloads = []
        downloadFailureMessages = []
        showingDownloadErrors = false
        downloadingPaths = Set(requests.map(\.remotePath))
        downloadItemCount = requests.count
        downloadItemIndex = 0
        stoppingDownload = false
        downloadRoute = nil
        downloadCompletedCount = 0
        downloadCancelledCount = 0
        footerStatusMessage = nil
        downloadProgress = nil
        lastDownloadedURL = nil
        let rust = RustTransfer.Configuration.forDownload()
        downloadTask = Task { @MainActor in
            let first = requests[0]
            let sharesConnection = requests.allSatisfy {
                $0.host == first.host && $0.configPath == first.configPath
                    && !remoteFileEditCoordinator.isBusy(host: $0.host, remotePath: $0.remotePath, configPath: $0.configPath)
                    && (try? PorterSFTPBatch.buildDownloadScript(remotePath: $0.remotePath,
                        localDestinationDirectory: $0.destination.path, remoteIsDirectory: $0.entry.isDirectory)) != nil
            }
            await PorterSSHTransferSession.withSession(enabled: sharesConnection, host: first.host,
                configPath: first.configPath) { @MainActor session in
                await performDownloads(requests, batchID: batchID, session: session, rust: rust)
            }
        }
    }

    private func performDownloads(_ requests: [BrowserDownloadRequest], batchID: UUID,
                                  session: PorterSSHTransferSession?, rust: RustTransfer.Configuration?) async {
        guard downloadBatchID == batchID else { return }
        var succeeded = 0
        var waveStart = ProcessInfo.processInfo.systemUptime
        var engines = [String]()
        var reasons = [String]()
        let results = await RemoteDownloader.downloadAll(requests, session: session, isBusy: { item in
            remoteFileEditCoordinator.isBusy(host: item.host, remotePath: item.remotePath, configPath: item.configPath)
        }, onRoute: { route in
            guard downloadBatchID == batchID else { return }
            downloadRoute = route
        }, onStart: { start, _ in
            downloadRoute = nil
            waveStart = ProcessInfo.processInfo.systemUptime
            downloadItemIndex = start + 1
            downloadProgress = nil
        }, onProgress: { start, progress in
            Task { @MainActor in
                guard downloadBatchID == batchID, downloadItemIndex == start + 1, downloadTask != nil else { return }
                downloadProgress = progress
            }
        }, onResults: { completed, localFailures in
            let metrics = downloadRoute?.metrics(completed, requests: requests,
                duration: ProcessInfo.processInfo.systemUptime - waveStart)
            if let metrics, !completed.isEmpty {
                if !engines.contains(metrics.engineLabel) { engines.append(metrics.engineLabel) }
                if let reason = metrics.fallbackReason, !reasons.contains(reason) { reasons.append(reason) }
            }
            var history = [TransferHistoryRecord]()
            for (index, result) in completed {
                let request = requests[index]
                let localURL = request.destination.appendingPathComponent(request.entry.name, isDirectory: request.entry.isDirectory)
                history.append(TransferHistoryRecord(
                    host: request.host, operation: .download, remotePath: request.remotePath,
                    localPath: localURL.path, outcome: TransferHistoryStore.outcome(for: result), message: result.message,
                    metrics: localFailures.contains(index) ? nil : metrics
                ))
                if result.succeeded {
                    succeeded += 1
                    lastDownloadedURL = localURL
                } else if !result.wasCancelled {
                    downloadFailureMessages.append("\(request.entry.name)：\(result.detail ?? result.message)")
                }
                downloadingPaths.remove(request.remotePath)
            }
            downloadCompletedCount = succeeded
            transferHistory.add(contentsOf: history)
        }, rust: rust)
        let failures = zip(requests, results).compactMap { $1.succeeded ? nil : $0 }
        guard downloadBatchID == batchID else { return }
        downloadCancelledCount = results.filter(\.wasCancelled).count
        downloadingPaths = []
        failedDownloads = failures
        downloadProgress = nil
        downloadTask = nil
        var summary = ["已下载 \(succeeded) 项"]
        if failures.count > downloadCancelledCount { summary.append("失败 \(failures.count - downloadCancelledCount) 项") }
        if downloadCancelledCount > 0 { summary.append("取消 \(downloadCancelledCount) 项") }
        summary += engines + reasons
        footerStatusMessage = summary.joined(separator: " · ")
    }

    var downloadStatusBar: some View {
        HStack(spacing: 10) {
            if downloadTask != nil {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(stoppingDownload ? "正在取消下载…" : "已下载 \(downloadCompletedCount)/\(downloadItemCount) 项")
                            .font(.caption.weight(.medium))
                        if let route = downloadRoute {
                            Text(route.engine)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.porterAccent)
                            if let reason = route.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let progress = downloadProgress {
                        if let file = progress.currentFile {
                            Text(file).font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                        Text(downloadProgressLabel(progress))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("取消下载") {
                    stoppingDownload = true
                    downloadTask?.cancel()
                }
                .disabled(stoppingDownload)
                .controlSize(.small)
            } else if !failedDownloads.isEmpty {
                let onlyCancelled = downloadCancelledCount == failedDownloads.count
                Image(systemName: onlyCancelled ? "pause.circle" : "exclamationmark.circle")
                    .foregroundStyle(onlyCancelled ? Color.secondary : Color.orange)
                Text("\(failedDownloads.count) 项未完成").font(.caption)
                Spacer()
                Button("查看详情") { showingDownloadErrors = true }
                    .controlSize(.small)
                    .popover(isPresented: $showingDownloadErrors) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("未完成的下载").font(.headline)
                                if downloadCancelledCount > 0 {
                                    Text("已取消 \(downloadCancelledCount) 项，已完成的文件已保留。")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                ForEach(Array(downloadFailureMessages.enumerated()), id: \.offset) { _, message in
                                    let issue = RemoteConnectionIssue.classify(message)
                                    if issue.kind != .unknown {
                                        Text(issue.guidance).font(.callout).foregroundStyle(.secondary)
                                    }
                                    Text(message).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    Divider()
                                }
                            }.padding(18)
                        }.frame(width: 400, height: 260)
                    }
                Button(onlyCancelled ? "重新下载未完成项" : "重试未完成项") { startDownloads(failedDownloads) }
                    .controlSize(.small)
            } else {
                Text(selectedDownloadEntries.isEmpty ? "⌘ 多选 · ⇧ 连续选择 · 双击进入目录" : "已选择 \(selectedDownloadEntries.count) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !selectedDownloadEntries.isEmpty {
                    Button("下载所选") { chooseDestinationAndDownload(selectedDownloadEntries) }
                        .controlSize(.small)
                        .disabled(!selectedDownloadEntries.allSatisfy(canDownload))
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(Color.porterSurface.opacity(0.65))
    }

    func downloadProgressLabel(_ progress: SFTPTransferProgress) -> String {
        guard progress.hasByteProgress else { return "等待传输字节信息…" }
        var parts = [ByteCountFormatter.string(fromByteCount: progress.transferredBytes, countStyle: .file)]
        if let total = progress.totalBytes, total > 0 {
            parts.append("/ " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
            parts.append("\(Int(min(1, max(0, Double(progress.transferredBytes) / Double(total))) * 100))%")
        }
        if let speed = progress.bytesPerSecond, speed.isFinite, speed > 0, speed < Double(Int64.max) {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s")
        }
        if let remaining = progress.estimatedTimeRemaining, remaining.isFinite, remaining > 0, remaining < Double(Int.max) {
            parts.append("剩余约 \(Int(remaining.rounded(.up))) 秒")
        }
        return parts.joined(separator: " ")
    }
}
