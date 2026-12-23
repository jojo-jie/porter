import Darwin
import Foundation
import OSLog
import PorterCore

/// SFTP may truncate an existing target or follow a link. Give each lane an
/// empty directory on the destination volume and publish only confirmed items.
final class DownloadStaging: Sendable {
    let directory: URL
    private let destination: URL

    private let parentFD: Int32
    private let stagingFD: Int32
    private let basename = ".porter-\(UUID().uuidString)"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    init(destination: URL) throws {
        self.destination = destination
        directory = destination.appendingPathComponent(basename, isDirectory: true)
        let parent = open(destination.path, O_SEARCH | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            guard mkdirat(parent, basename, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let fd = openat(parent, basename, Self.directoryFlags)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            parentFD = parent
            stagingFD = fd
        } catch {
            close(parent)
            throw error
        }
    }

    deinit {
        close(stagingFD)
        close(parentFD)
    }

    // Pin the original inode for the entire transfer, including cancellation.
    // Check both the SFTP path and the entry under the original destination.
    private var isOriginalDirectory: Bool {
        var original = stat(), entry = stat(), path = stat()
        return fstat(stagingFD, &original) == 0
            && fstatat(parentFD, basename, &entry, AT_SYMLINK_NOFOLLOW) == 0
            && entry.st_dev == original.st_dev && entry.st_ino == original.st_ino
            && lstat(directory.path, &path) == 0
            && path.st_dev == original.st_dev && path.st_ino == original.st_ino
    }

    func cleanup() {
        guard isOriginalDirectory else { return }
        // Never recursively remove by path, even after a successful identity check.
        Self.removeContents(openat(stagingFD, ".", Self.directoryFlags))
        guard isOriginalDirectory else { return }
        if unlinkat(parentFD, basename, AT_REMOVEDIR) != 0 {
            let code = errno
            Logger().error("Download staging cleanup failed (code \(code))")
        }
    }

    // fdopendir takes ownership. Keep only one descriptor per directory level.
    private static func removeContents(_ fd: Int32) {
        guard fd >= 0 else { return }
        guard let stream = fdopendir(fd) else {
            close(fd)
            return
        }
        defer { closedir(stream) }
        var parent = stat()
        guard fstat(fd, &parent) == 0 else { return }
        while let entry = readdir(stream) {
            withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                guard let name = bytes.bindMemory(to: CChar.self).baseAddress,
                      strcmp(name, ".") != 0, strcmp(name, "..") != 0 else { return }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == parent.st_dev else { return }
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    unlinkat(fd, name, 0)
                    return
                }
                if unlinkat(fd, name, AT_REMOVEDIR) == 0 { return }
                // get -rp preserves remote directory permissions, including mode 000.
                if info.st_mode & 0o700 != 0o700 {
                    guard fchmodat(fd, name, 0o700, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                }
                let child = openat(fd, name, directoryFlags)
                guard child >= 0 else { return }
                var opened = stat()
                guard fstat(child, &opened) == 0, opened.st_dev == info.st_dev,
                      opened.st_ino == info.st_ino else {
                    close(child)
                    return
                }
                removeContents(child)
                unlinkat(fd, name, AT_REMOVEDIR)
            }
        }
    }

    private static func invalidName(_ name: String) -> RemoteOperationResult? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: "下载文件名无效。")
        }
        return nil
    }

    static func conflict(for name: String, in destination: URL) -> RemoteOperationResult? {
        if let error = invalidName(name) { return error }
        var info = stat()
        if lstat(destination.appendingPathComponent(name).path, &info) == 0 {
            return conflictResult(name)
        }
        guard errno == ENOENT else {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: "无法检查本地目标：\(name)")
        }
        return nil
    }

    private static func conflictResult(_ name: String) -> RemoteOperationResult {
        RemoteOperationResult(status: .failure(exitCode: nil),
            message: "本地已有同名文件、目录或链接，未覆盖：\(name)。请移走同名项后重试，或另选下载目录。")
    }

    func publish(_ name: String, result: RemoteOperationResult) -> RemoteOperationResult {
        guard result.succeeded else { return result }
        if let error = Self.invalidName(name) { return error }
        guard isOriginalDirectory else {
            return RemoteOperationResult(status: .failure(exitCode: nil), message: "下载暂存目录已变更，未保存文件，请重试。")
        }
        let target = destination.appendingPathComponent(name)
        guard renameatx_np(stagingFD, name, parentFD, name, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY { return Self.conflictResult(name) }
            return RemoteOperationResult(status: .failure(exitCode: nil),
                message: "无法保存下载项目：\(name)（\(String(cString: strerror(code)))）")
        }
        return RemoteOperationResult(status: .success, message: "下载完成（SFTP）：\(target.path)")
    }
}
