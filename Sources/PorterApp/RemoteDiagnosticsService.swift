import Foundation
import PorterCore

struct RemoteSearchResult: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
}

enum RemoteSearchService {
    static func search(host: String, directory: String, query: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) async -> RemoteOperationResultWithValue<[RemoteSearchResult]> {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return .success([], message: "请输入搜索关键词。")
        }

        let pattern = "*\(trimmedQuery)*"
        let script = """
        set -e
        \(RemoteShellPath.changeDirectoryCommand(for: directory))
        find . -maxdepth 4 -mindepth 1 -iname \(RemoteShellPath.shellSingleQuoted(pattern)) -print 2>/dev/null | head -n 80
        """

        let result = await PorterSSH.runAsync(host: host, remoteCommand: script, configPath: configPath)
        if result.wasCancelled {
            return .failure(RemoteOperationResult(status: .cancelled, message: "远端请求已取消。"))
        }
        guard result.exitCode == 0 else {
            return .failure(
                RemoteOperationResult.subprocessFailure(
                    prefix: "远端搜索失败",
                    exitCode: result.exitCode,
                    output: result.output
                )
            )
        }

        let paths = parseSearchOutput(result.output)
        return .success(paths, message: paths.isEmpty ? "未找到匹配项目。" : "找到 \(paths.count) 个匹配项目。")
    }

    static func parseSearchOutput(_ output: String) -> [RemoteSearchResult] {
        output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line -> String in
                let raw = String(line)
                return raw.hasPrefix("./") ? String(raw.dropFirst(2)) : raw
            }
            .filter { !$0.isEmpty }
            .map(RemoteSearchResult.init(path:))
    }


}

enum RemoteLogTailService {
    static func tail(host: String, remotePath: String, lineCount: Int = 200, configPath: String? = SSHConfigPathResolver.preferredConfigPath) async -> RemoteOperationResultWithValue<String> {
        let safeLineCount = min(max(lineCount, 20), 500)
        let script = """
        set -e
        tail -n \(safeLineCount) -- \(RemoteShellPath.remotePathShellArgument(for: remotePath))
        """

        let result = await PorterSSH.runAsync(host: host, remoteCommand: script, configPath: configPath)

        if result.wasCancelled {
            return .failure(RemoteOperationResult(status: .cancelled, message: "远端请求已取消。"))
        }
        guard result.exitCode == 0 else {
            return .failure(
                RemoteOperationResult.subprocessFailure(
                    prefix: "读取尾部失败",
                    exitCode: result.exitCode,
                    output: result.output
                )
            )
        }

        return .success(result.output, message: "已读取尾部 \(safeLineCount) 行。")
    }
}

enum RemoteDiskSpaceService {
    static func fetch(host: String, directory: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) async -> RemoteOperationResultWithValue<String> {
        let script = """
        set -e
        \(RemoteShellPath.changeDirectoryCommand(for: directory))
        df -h . 2>/dev/null | awk 'NR==2 {print $4 " 可用 / " $2 " 总计（已用 " $5 "）"}'
        """

        let result = await PorterSSH.runAsync(host: host, remoteCommand: script, configPath: configPath)

        if result.wasCancelled {
            return .failure(RemoteOperationResult(status: .cancelled, message: "远端请求已取消。"))
        }
        guard result.exitCode == 0 else {
            return .failure(
                RemoteOperationResult.subprocessFailure(
                    prefix: "磁盘空间读取失败",
                    exitCode: result.exitCode,
                    output: result.output
                )
            )
        }

        let summary = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(summary, message: summary.isEmpty ? "未能读取磁盘空间。" : summary)
    }
}

enum RemoteOperationResultWithValue<Value> {
    case success(Value, message: String)
    case failure(RemoteOperationResult)

    var value: Value? {
        if case .success(let value, _) = self { return value }
        return nil
    }

    var message: String {
        switch self {
        case .success(_, let message):
            return message
        case .failure(let result):
            return result.message
        }
    }
}

extension RemoteOperationResultWithValue: Sendable where Value: Sendable {}
