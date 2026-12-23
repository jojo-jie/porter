import Foundation
import PorterCore
import SwiftUI

struct UploadDestination {
    let host: SSHHost
    let remotePath: String
    let configPath: String?
}

struct UploadProgressSnapshot: Equatable {
    enum Phase: Equatable {
        case preparing
        case uploading
    }

    let phase: Phase
    let completedCount: Int
    let totalCount: Int
    let detail: String?
    var engineLabel: String? = nil
    var fallbackReason: String? = nil
    var currentFile: String? = nil
    var transferredBytes: Int64? = nil
    var totalBytes: Int64? = nil
    var bytesPerSecond: Double? = nil
    var estimatedTimeRemaining: TimeInterval? = nil

    var byteStatus: String? {
        guard let transferredBytes else { return nil }
        var text = ByteCountFormatter.string(fromByteCount: transferredBytes, countStyle: .file)
        if let totalBytes { text += " / " + ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file) }
        if let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(min(bytesPerSecond, Double(Int64.max / 2))), countStyle: .file) + "/s"
        }
        if let estimatedTimeRemaining, estimatedTimeRemaining.isFinite, estimatedTimeRemaining > 0 {
            text += " · 约剩余 \(Int(min(estimatedTimeRemaining.rounded(.up), 999999))) 秒"
        }
        return text
    }

    var fraction: Double? {
        guard let sent = transferredBytes, let total = totalBytes, total > 0 else { return nil }
        return min(1, max(0, Double(sent) / Double(total)))
    }

    var statusText: String {
        if phase == .preparing { return detail ?? "正在准备上传…" }
        if fraction == 1 { return "数据已传输，正在确认结果…" }
        if completedCount == 0 && totalCount > 1 { return "正在上传 · 共 \(totalCount) 项" }
        return totalCount > 1 ? "正在上传 · 已处理 \(completedCount) / \(totalCount) 项" : "正在上传"
    }

}

@MainActor
final class AppModel: ObservableObject {
    @Published var hosts: [SSHHost] = []
    @Published var selectedHostID: SSHHost.ID?
    @Published var defaultPaths: [String: String] = [:]
    @Published var isUploading = false
    @Published private(set) var isCancellingUpload = false
    @Published private(set) var lastUpload: UploadSummary?
    @Published private(set) var uploadDetails = ""
    @Published var pendingOverwrite: PendingOverwrite?
    @Published private(set) var failedUpload: FailedUpload?
    @Published private(set) var activeUploadDestination: UploadDestination?

    struct PendingOverwrite {
        let urls: [URL]
        let destination: UploadDestination
        let names: [String]
    }
    struct FailedUpload {
        let urls: [URL]
        let destination: UploadDestination
        let strategy: UploadConflictStrategy
    }

    func confirmOverwrite(_ pending: PendingOverwrite, transferHistory: TransferHistoryStore) {
        pendingOverwrite = nil
        upload(urls: pending.urls, conflictStrategy: .overwrite, transferHistory: transferHistory,
               destination: pending.destination, confirmedOverwrite: true)
    }

    func cancelOverwrite() {
        pendingOverwrite = nil
        log = "已取消上传，未覆盖远端项目。"
    }

    func retryFailedUpload(transferHistory: TransferHistoryStore) {
        guard let failed = failedUpload else { return }
        // A cancelled put can leave a partial file. Recheck and ask before replacing it.
        upload(urls: failed.urls, conflictStrategy: .overwrite, transferHistory: transferHistory,
               destination: failed.destination, isRetry: true)
    }

    @Published var isTestingConnection = false
    @Published var uploadProgress: UploadProgressSnapshot?
    @Published var log = ""
    @Published private(set) var uploadErrorDetail: String?
    @Published private(set) var connectionFailure: ConnectionFailure?

    struct ConnectionFailure {
        let host: String
        let configPath: String?
        let message: String
        var issue: RemoteConnectionIssue { .classify(message) }
    }
    @Published private(set) var transientNotice: TransientNotice?

    private let defaultsKey = "hostDefaultPaths"
    private var transientNoticeDismissTask: Task<Void, Never>?
    private var uploadCancellation: PorterSubprocessCancellation?
    private var hostsRefreshTask: Task<Void, Never>?
    private var hostsRefreshID = UUID()

    var selectedHost: SSHHost? {
        hosts.first { $0.id == selectedHostID }
    }

    var uploadDestination: UploadDestination? {
        guard let host = selectedHost else { return nil }
        return UploadDestination(host: host, remotePath: defaultPaths[host.id, default: ""], configPath: SSHConfigPathResolver.preferredConfigPath)
    }

    typealias UploadPreflight = @Sendable ([URL], String, String, PorterSubprocessCancellation?, String?) async -> Uploader.ConflictCheck
    private let uploadPreflight: UploadPreflight

    init(uploadPreflight: @escaping UploadPreflight = Uploader.preflightConflicts) {
        self.uploadPreflight = uploadPreflight
        loadDefaultPaths()
    }

    func refreshHosts(using config: SSHConfigPreferencesStore) {
        hostsRefreshTask?.cancel()
        let requestID = UUID()
        hostsRefreshID = requestID
        if let issue = SSHConfigPathResolver.validationIssue(forConfigPath: config.configPath) {
            hosts = []
            selectedHostID = nil
            log = issue
            return
        }

        let configURL = config.resolvedConfigURL
        let displayPath = config.displayPath
        hostsRefreshTask = Task { [weak self] in
            let (loadedHosts, exists) = await Task.detached(priority: .userInitiated) {
                (SSHConfigParser.loadHosts(configURL: configURL),
                 FileManager.default.fileExists(atPath: configURL.path))
            }.value
            guard !Task.isCancelled, let self, self.hostsRefreshID == requestID else { return }
            if self.hosts != loadedHosts { self.hosts = loadedHosts }
            if !loadedHosts.contains(where: { $0.id == self.selectedHostID }) {
                self.selectedHostID = loadedHosts.first?.id
            }
            if loadedHosts.isEmpty {
                self.log = exists
                    ? "未在 \(displayPath) 中找到可展示的 Host alias。"
                    : "找不到 SSH 配置文件：\(displayPath)"
            }
        }
    }

    func testConnection() {
        guard let host = selectedHost else {
            presentTransientNotice("请先选择主机。", kind: .error)
            return
        }
        guard !isTestingConnection else { return }

        isTestingConnection = true
        connectionFailure = nil
        let configPath = SSHConfigPathResolver.preferredConfigPath
        let hostName = host.name
        Task.detached {
            let result = await ConnectionPreflight.test(hostAlias: hostName, configPath: configPath)
            await MainActor.run {
                self.isTestingConnection = false
                guard self.selectedHost?.name == hostName,
                      SSHConfigPathResolver.preferredConfigPath == configPath else { return }
                switch result.status {
                case .success:
                    self.presentTransientNotice(result.message, kind: .success)
                case .failure:
                    self.connectionFailure = ConnectionFailure(host: hostName, configPath: configPath, message: result.message)
                }
            }
        }
    }

    func cancelUpload() {
        guard let uploadCancellation, !isCancellingUpload else { return }
        isCancellingUpload = true
        uploadCancellation.cancel()
    }

    func presentTransientNotice(_ message: String, kind: TransientNotice.Kind, duration: Duration = .seconds(2)) {
        transientNoticeDismissTask?.cancel()
        let notice = TransientNotice(message: message, kind: kind)
        withAnimation(.easeOut(duration: 0.2)) {
            transientNotice = notice
        }
        transientNoticeDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, transientNotice?.id == notice.id else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                transientNotice = nil
            }
        }
    }

    func pathBinding(for host: SSHHost) -> Binding<String> {
        Binding(
            get: { self.defaultPaths[host.id, default: ""] },
            set: { newValue in
                self.defaultPaths[host.id] = newValue
                self.saveDefaultPaths()
            }
        )
    }

    func upload(
        urls: [URL],
        conflictStrategy: UploadConflictStrategy,
        transferHistory: TransferHistoryStore? = nil,
        destination: UploadDestination? = nil,
        confirmedOverwrite: Bool = false,
        isRetry: Bool = false
    ) {
        guard let destination = destination ?? uploadDestination else {
            log = "请先选择主机。"
            return
        }
        let host = destination.host
        guard !isUploading, pendingOverwrite == nil else { return }
        let remotePath = destination.remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remotePath.isEmpty else {
            log = "请先为 \(host.name) 设置默认远程目录。"
            return
        }
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else {
            log = "没有可上传的本地文件。"
            return
        }

        let cancellation = PorterSubprocessCancellation()
        uploadCancellation = cancellation
        isUploading = true
        isCancellingUpload = false
        lastUpload = nil
        uploadDetails = ""
        // A retry still owns the original queue until the transfer returns a new one.
        // Dismissing the overwrite alert can clear pendingOverwrite before its action.
        if !isRetry { failedUpload = nil }
        uploadErrorDetail = nil
        activeUploadDestination = destination
        uploadProgress = UploadProgressSnapshot(phase: .preparing, completedCount: 0, totalCount: fileURLs.count, detail: nil)
        log = "开始上传 \(fileURLs.count) 个项目到 \(host.name):\(remotePath)"

        let hostName = host.name
        let rust = RustTransfer.Configuration.forUpload()
        Task.detached { [uploadPreflight] in
            if conflictStrategy == .overwrite && !confirmedOverwrite {
                let check = await uploadPreflight(fileURLs, hostName, remotePath, cancellation, destination.configPath)
                if cancellation.isCancelled || !check.result.succeeded || !check.conflictingNames.isEmpty {
                    await MainActor.run {
                        self.isUploading = false
                        self.isCancellingUpload = false
                        self.uploadProgress = nil
                        self.uploadCancellation = nil
                        if check.result.succeeded && !cancellation.isCancelled {
                            self.pendingOverwrite = PendingOverwrite(urls: fileURLs, destination: destination, names: check.conflictingNames)
                            self.log = "检测到同名项目，等待确认。"
                        } else {
                            self.uploadErrorDetail = check.result.detail
                            self.log = cancellation.isCancelled ? "上传已取消。" : check.result.message
                            if !check.result.wasCancelled && !cancellation.isCancelled {
                                self.failedUpload = FailedUpload(urls: fileURLs, destination: destination, strategy: conflictStrategy)
                            }
                        }
                    }
                    return
                }
            }
            let result = await Uploader.upload(
                fileURLs: fileURLs,
                host: hostName,
                remotePath: remotePath,
                conflictStrategy: conflictStrategy,
                cancellation: cancellation,
                configPath: destination.configPath,
                onProgress: { update in
                    Task { @MainActor in
                        guard self.uploadCancellation === cancellation else { return }
                        self.uploadProgress = UploadProgressSnapshot(
                            phase: update.phase == .preparing ? .preparing : .uploading,
                            completedCount: update.completedCount,
                            totalCount: update.totalCount,
                            detail: update.detail,
                            engineLabel: update.engineLabel,
                            fallbackReason: update.fallbackReason,
                            currentFile: update.currentFile,
                            transferredBytes: update.transferredBytes,
                            totalBytes: update.totalBytes,
                            bytesPerSecond: update.bytesPerSecond,
                            estimatedTimeRemaining: update.estimatedTimeRemaining
                        )
                    }
                },
                rust: rust,
                // Existing remote names can alias the same file through links.
                parallelism: confirmedOverwrite ? 1 : nil
            )

            await MainActor.run {
                self.isUploading = false
                self.isCancellingUpload = false
                self.uploadProgress = nil
                self.uploadCancellation = nil
                self.uploadErrorDetail = result.result.detail
                self.failedUpload = result.failedFileURLs.isEmpty ? nil :
                    FailedUpload(urls: result.failedFileURLs, destination: destination, strategy: conflictStrategy)
                self.lastUpload = result.summary
                self.uploadDetails = result.message
                if let summary = result.summary {
                    self.log = summary.message
                } else {
                    self.log = result.message
                }
                transferHistory?.add(
                    TransferHistoryRecord(
                        host: hostName,
                        operation: .upload,
                        remotePath: remotePath,
                        localPath: fileURLs.map(\.lastPathComponent).joined(separator: ", "),
                        outcome: result.wasCancelled ? .cancelled : TransferHistoryStore.outcome(for: result.result),
                        message: self.log, metrics: result.summary?.metrics
                    )
                )
            }
        }
    }

    private func loadDefaultPaths() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return
        }
        defaultPaths = decoded
    }

    private func saveDefaultPaths() {
        guard let data = try? JSONEncoder().encode(defaultPaths) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
