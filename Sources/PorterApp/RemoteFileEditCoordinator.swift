import AppKit
import Foundation
import PorterCore

/// Downloads a remote file to a cache staging copy, opens it in the default app, and uploads on save.
@MainActor
final class RemoteFileEditCoordinator: ObservableObject {
    @Published private(set) var busySessionKeys: Set<String> = []

    private struct Session {
        let id = UUID()
        let host: String
        let configPath: String?
        let remotePath: String
        let fileName: String
        let localURL: URL
        let remoteParentDirectory: String
        var syncRevision: RemoteEditSyncRevision
        var acceptsUploads: Bool
        var watcher: DirectoryChangeWatcher?
        var debouncedUploadTask: Task<Void, Never>?
        var isUploading: Bool
        /// Set when the local file changes while an upload is in flight.
        var pendingUploadAfterCurrent: Bool
    }

    private var sessions: [String: Session] = [:]

    func sessionKey(host: String, remotePath: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) -> String {
        Self.cacheHostIdentity(host: host, configPath: configPath) + "|" + Self.canonicalRemotePath(remotePath)
    }

    /// Config scopes the alias: identical names in two config files may point at different servers.
    static func cacheHostIdentity(host: String, configPath: String?) -> String {
        let config = SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath).last ?? ""
        return "connection-" + RemoteEditCache.remotePathHash("\(host.utf8.count):\(host)\(config)")
    }

    func isBusy(host: String, remotePath: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) -> Bool {
        let key = sessionKey(host: host, remotePath: remotePath, configPath: configPath)
        return busySessionKeys.contains { Self.isSameOrDescendantSessionKey($0, of: key) }
    }

    nonisolated static func isSameOrDescendantSessionKey(_ candidate: String, of parent: String) -> Bool {
        candidate == parent || candidate.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }

    func hasEditSession(host: String, remotePath: String) -> Bool {
        sessions[sessionKey(host: host, remotePath: remotePath)] != nil
    }

    /// Clears a finished local edit session before a remote mutation such as rename/delete.
    ///
    /// Closing the default app does not reliably emit a filesystem event, so clean sessions can otherwise
    /// remain in memory and block remote operations indefinitely.
    func remoteMutationBlockMessage(
        host: String, remotePath: String, fileName: String,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath
    ) -> String? {
        pruneSessionsWithMissingLocalFiles()
        let key = sessionKey(host: host, remotePath: remotePath, configPath: configPath)
        let matchingKeys = sessions.keys.filter { Self.isSameOrDescendantSessionKey($0, of: key) }
        if busySessionKeys.contains(where: { Self.isSameOrDescendantSessionKey($0, of: key) }) {
            return "无法操作：\(fileName) 或其子文件正在同步本地编辑，请稍后重试。"
        }
        for sessionKey in matchingKeys {
            guard let session = sessions[sessionKey] else { continue }
            if session.isUploading {
                return "无法操作：\(fileName) 或其子文件正在同步本地编辑，请稍后重试。"
            }
            if Self.localFileNeedsUpload(session: session) {
                handleLocalFileChange(sessionKey: sessionKey)
                return "无法操作：\(fileName) 或其子文件还有本地编辑未同步，请等待同步完成后重试。"
            }
        }
        // End clean child sessions as well: a later save must not recreate a renamed/deleted path.
        for sessionKey in matchingKeys { endSession(sessionKey: sessionKey) }
        return nil
    }

    var hasActiveEditSessions: Bool {
        !sessions.isEmpty
    }

    var isBusyForAnySession: Bool {
        !busySessionKeys.isEmpty
    }

    /// Drops in-memory edit sessions after local staging files were removed (e.g. cache clear).
    func discardAllSessions() {
        for key in sessions.keys {
            sessions[key]?.debouncedUploadTask?.cancel()
        }
        sessions.removeAll()
        busySessionKeys.removeAll()
    }

    /// Ends sessions whose local staging file no longer exists.
    func pruneSessionsWithMissingLocalFiles() {
        for key in sessions.keys where sessions[key] != nil {
            guard let session = sessions[key] else { continue }
            if !FileManager.default.fileExists(atPath: session.localURL.path) {
                endSession(sessionKey: key)
            }
        }
    }

    /// Prepares staging copy (if needed), opens the default app, and watches for saves.
    func beginEdit(host: String, remotePath: String, fileName: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) async -> String {
        pruneSessionsWithMissingLocalFiles()
        let normalizedRemotePath = Self.canonicalRemotePath(remotePath)
        let key = sessionKey(host: host, remotePath: remotePath, configPath: configPath)
        if let existing = sessions[key] {
            if !FileManager.default.fileExists(atPath: existing.localURL.path) {
                sessions.removeValue(forKey: key)
                busySessionKeys.remove(key)
            } else {
                NSWorkspace.shared.open(existing.localURL)
                return "已用默认应用打开：\(fileName)（保存后将自动上传）"
            }
        }

        guard !busySessionKeys.contains(key) else {
            return "正在准备编辑：\(fileName)，请稍后。"
        }
        busySessionKeys.insert(key)

        let stagingDirectory: URL
        let localURL: URL
        do {
            (stagingDirectory, localURL) = try Self.stagingLocations(
                host: host,
                remotePath: normalizedRemotePath,
                fileName: fileName,
                configPath: configPath
            )
        } catch {
            busySessionKeys.remove(key)
            return "无法创建编辑暂存目录：\(error.localizedDescription)"
        }

        if FileManager.default.fileExists(atPath: localURL.path) {
            busySessionKeys.remove(key)
            return activateEditSession(
                key: key,
                host: host,
                remotePath: normalizedRemotePath,
                fileName: fileName,
                stagingDirectory: stagingDirectory,
                localURL: localURL,
                configPath: configPath,
                openedFromCache: true
            )
        }

        let downloadResult = await RemoteDownloader.download(
            host: host,
            remotePath: normalizedRemotePath,
            destinationDirectory: stagingDirectory,
            remoteIsDirectory: false,
            configPath: configPath
        )
        guard downloadResult.succeeded else {
            // The downloader cleans its private staging area. A conflicting file is not ours.
            busySessionKeys.remove(key)
            return downloadResult.message.replacingOccurrences(of: "下载完成", with: "无法开始编辑")
        }

        guard FileManager.default.fileExists(atPath: localURL.path) else {
            busySessionKeys.remove(key)
            return "下载后未找到本地文件，无法打开：\(fileName)"
        }

        busySessionKeys.remove(key)
        return activateEditSession(
            key: key,
            host: host,
            remotePath: normalizedRemotePath,
            fileName: fileName,
            stagingDirectory: stagingDirectory,
            localURL: localURL,
            configPath: configPath,
            openedFromCache: false
        )
    }

    private func activateEditSession(
        key: String,
        host: String,
        remotePath: String,
        fileName: String,
        stagingDirectory: URL,
        localURL: URL,
        configPath: String?,
        openedFromCache: Bool
    ) -> String {
        let parentDirectory = Self.remoteParentDirectory(of: remotePath)
        var session = Session(
            host: host,
            configPath: configPath,
            remotePath: remotePath,
            fileName: fileName,
            localURL: localURL,
            remoteParentDirectory: parentDirectory,
            syncRevision: RemoteEditSyncRevision(syncedModificationDate: Self.fileModificationDate(at: localURL)),
            acceptsUploads: false,
            watcher: nil,
            debouncedUploadTask: nil,
            isUploading: false,
            pendingUploadAfterCurrent: false
        )

        session.watcher = DirectoryChangeWatcher(directoryURL: stagingDirectory) { [weak self] in
            Task { @MainActor in
                self?.handleLocalFileChange(sessionKey: key)
            }
        }
        guard session.watcher != nil else {
            return "无法监视编辑暂存目录，保存后将无法自动上传。请检查磁盘权限或稍后重试。"
        }

        sessions[key] = session
        NSWorkspace.shared.open(localURL)
        sessions[key]?.acceptsUploads = true

        if openedFromCache {
            return "已用默认应用打开：\(fileName)（使用本地缓存，保存后将自动上传）"
        }
        return "已用默认应用打开：\(fileName)（保存后将自动上传到远端）"
    }

    private func handleLocalFileChange(sessionKey: String) {
        guard var session = sessions[sessionKey] else { return }
        guard session.acceptsUploads else { return }
        guard FileManager.default.fileExists(atPath: session.localURL.path) else {
            endSession(sessionKey: sessionKey)
            return
        }

        if session.isUploading {
            session.pendingUploadAfterCurrent = true
            sessions[sessionKey] = session
            return
        }

        guard Self.localFileNeedsUpload(session: session) else { return }

        session.debouncedUploadTask?.cancel()
        session.debouncedUploadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            await self?.uploadIfNeeded(sessionKey: sessionKey)
        }
        sessions[sessionKey] = session
    }

    private func uploadIfNeeded(sessionKey: String) async {
        guard var session = sessions[sessionKey] else { return }
        guard session.acceptsUploads, !session.isUploading else { return }
        guard FileManager.default.fileExists(atPath: session.localURL.path) else {
            endSession(sessionKey: sessionKey)
            return
        }
        guard Self.localFileNeedsUpload(session: session) else { return }

        let mtimeBeforeUpload = Self.fileModificationDate(at: session.localURL)
        session.isUploading = true
        session.pendingUploadAfterCurrent = false
        sessions[sessionKey] = session
        busySessionKeys.insert(sessionKey)

        let uploadingSessionID = session.id
        let result = await Self.uploadFile(
            host: session.host,
            localURL: session.localURL,
            remoteDirectory: session.remoteParentDirectory,
            configPath: session.configPath
        )

        // A cancelled upload must not update a replacement session with the same path.
        guard var session = sessions[sessionKey], session.id == uploadingSessionID else { return }

        session.isUploading = false
        busySessionKeys.remove(sessionKey)

        if result.succeeded {
            // Only the revision observed before the transfer is known to have been sent.
            // A save during SFTP must remain dirty and trigger another transfer.
            session.syncRevision.didUpload(modificationDateAtStart: mtimeBeforeUpload)
        }
        sessions[sessionKey] = session

        postSyncNotification(for: session, success: result.succeeded, message: result.message)

        guard result.succeeded else { return }

        let mtimeAfterUpload = Self.fileModificationDate(at: session.localURL)
        let changedDuringUpload = Self.fileModificationAdvanced(from: mtimeBeforeUpload, to: mtimeAfterUpload)
        let needsFollowUpUpload = session.pendingUploadAfterCurrent
            || changedDuringUpload
            || Self.localFileNeedsUpload(session: session)

        guard needsFollowUpUpload else { return }

        session.pendingUploadAfterCurrent = false
        sessions[sessionKey] = session
        await uploadIfNeeded(sessionKey: sessionKey)
    }

    private func postSyncNotification(for session: Session, success: Bool, message: String) {
        let notificationName: Notification.Name = success
            ? .porterRemoteEditSyncSucceeded
            : .porterRemoteEditSyncFailed
        NotificationCenter.default.post(
            name: notificationName,
            object: nil,
            userInfo: [
                "fileName": session.fileName,
                "message": message,
            ]
        )
    }

    private static func localFileNeedsUpload(session: Session) -> Bool {
        guard FileManager.default.fileExists(atPath: session.localURL.path) else { return false }
        return session.syncRevision.needsUpload(modificationDate: fileModificationDate(at: session.localURL))
    }

    private static func fileModificationAdvanced(from before: Date?, to after: Date?) -> Bool {
        guard let before, let after else {
            return before != after
        }
        return after != before
    }

    private static func uploadFile(host: String, localURL: URL, remoteDirectory: String, configPath: String?) async -> RemoteOperationResult {
        let script: String
        do {
            script = try PorterSFTPBatch.buildUploadScript(
                remoteDirectory: remoteDirectory,
                localAbsolutePath: localURL.path,
                isDirectory: false
            )
        } catch {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: error.localizedDescription)
        }
        let result = await PorterSFTPBatch.runAsync(host: host, batchScript: script, configPath: configPath)
        if result.wasCancelled {
            return RemoteOperationResult(status: .cancelled, message: "编辑同步已取消。")
        }

        if result.exitCode == 0 {
            return RemoteOperationResult(
                status: .success,
                message: "已同步到远端：\(localURL.lastPathComponent)"
            )
        }
        return RemoteOperationResult.subprocessFailure(
            prefix: "上传失败",
            exitCode: result.exitCode,
            output: result.output
        )
    }

    private func endSession(sessionKey: String) {
        sessions[sessionKey]?.debouncedUploadTask?.cancel()
        sessions.removeValue(forKey: sessionKey)
        busySessionKeys.remove(sessionKey)
    }

    private static func canonicalRemotePath(_ remotePath: String) -> String {
        RemoteEditCache.canonicalCachePath(remotePath)
    }

    private static func remoteParentDirectory(of remoteFilePath: String) -> String {
        let segments = RemotePathCodec.split(remoteFilePath)
        guard segments.count > 1 else {
            return segments.first == "/" ? "/" : "~"
        }
        return RemotePathCodec.join(Array(segments.dropLast()))
    }

    private static func stagingLocations(host: String, remotePath: String, fileName: String, configPath: String?) throws -> (directory: URL, file: URL) {
        let directory = try RemoteEditCache.stagingDirectoryURL(host: cacheHostIdentity(host: host, configPath: configPath), remotePath: remotePath)
        return (directory, directory.appendingPathComponent(fileName, isDirectory: false))
    }

    private static func fileModificationDate(at url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}

final class DirectoryChangeWatcher {
    private let source: DispatchSourceFileSystemObject
    private let onChange: @Sendable () -> Void

    init?(directoryURL: URL, onChange: @escaping @Sendable () -> Void) {
        let fd = open(directoryURL.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        self.onChange = onChange
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .link, .rename, .revoke],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler {
            close(fd)
        }
        self.source = source
        source.resume()
    }

    deinit {
        source.cancel()
    }
}

extension Notification.Name {
    static let porterRemoteEditSyncFailed = Notification.Name("porter.remoteEditSyncFailed")
    static let porterRemoteEditSyncSucceeded = Notification.Name("porter.remoteEditSyncSucceeded")
}

/// Tracks the revision acknowledged by a completed transfer, rather than the latest local save.
struct RemoteEditSyncRevision {
    private(set) var syncedModificationDate: Date?

    mutating func didUpload(modificationDateAtStart: Date?) {
        syncedModificationDate = modificationDateAtStart
    }

    func needsUpload(modificationDate: Date?) -> Bool {
        guard let modificationDate else { return false }
        return modificationDate != syncedModificationDate
    }
}
