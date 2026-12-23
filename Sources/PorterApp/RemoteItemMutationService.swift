import Foundation
import PorterCore

enum RemoteItemMutationService {
    enum NewItemKind: Equatable {
        case folder
        case file

        var label: String {
            switch self {
            case .folder: "文件夹"
            case .file: "空文件"
            }
        }
    }

    static func createItem(host: String, remotePath: String, kind: NewItemKind, name: String) async -> RemoteOperationResult {
        let commandLine: String =
            switch kind {
            case .folder:
                RemoteShellPath.createDirectoryShellCommand(path: remotePath)
            case .file:
                RemoteShellPath.createEmptyFileShellCommand(path: remotePath)
            }
        let bash = """
        set -e
        \(commandLine)
        """
        let result = await run(host: host, bash: bash)

        if result.wasCancelled {
            return RemoteOperationResult(status: .cancelled, message: "远端操作已取消，请刷新目录确认结果。")
        }
        if result.exitCode == 0 {
            return RemoteOperationResult(status: .success, message: "已新建\(kind.label)：\(name)")
        }
        if result.exitCode == 2 {
            return RemoteOperationResult(
                status: .failure(exitCode: result.exitCode),
                message: "无法新建：「\(name)」已存在于当前目录。"
            )
        }
        return RemoteOperationResult.subprocessFailure(
            prefix: "新建失败",
            exitCode: result.exitCode,
            output: result.output
        )
    }

    static func renameItem(host: String, oldPath: String, newPath: String, oldName: String, newName: String) async -> RemoteOperationResult {
        let bash = """
        set -e
        \(RemoteShellPath.moveItemShellCommand(from: oldPath, to: newPath))
        """
        let result = await run(host: host, bash: bash)

        if result.wasCancelled {
            return RemoteOperationResult(status: .cancelled, message: "远端操作已取消，请刷新目录确认结果。")
        }
        if result.exitCode == 0 {
            return RemoteOperationResult(status: .success, message: "重命名完成：\(oldName) → \(newName)")
        }
        return RemoteOperationResult.subprocessFailure(
            prefix: "重命名失败",
            exitCode: result.exitCode,
            output: result.output
        )
    }

    static func deleteItem(host: String, remotePath: String, isDirectory: Bool, name: String) async -> RemoteOperationResult {
        let bash = """
        set -e
        \(RemoteShellPath.removeItemShellCommand(path: remotePath, recursive: isDirectory))
        """
        let result = await run(host: host, bash: bash)

        if result.wasCancelled {
            return RemoteOperationResult(status: .cancelled, message: "远端操作已取消，请刷新目录确认结果。")
        }
        if result.exitCode == 0 {
            return RemoteOperationResult(status: .success, message: "删除完成：\(name)")
        }
        return RemoteOperationResult.subprocessFailure(
            prefix: "删除失败",
            exitCode: result.exitCode,
            output: result.output
        )
    }

    private static func run(host: String, bash: String) async -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        await PorterSSH.runAsync(host: host, remoteCommand: bash)
    }
}
