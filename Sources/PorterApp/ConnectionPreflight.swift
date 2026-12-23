import Foundation
import PorterCore

enum ConnectionPreflight {
    struct Result: Sendable {
        enum Status: Sendable {
            case success
            case failure
        }

        let status: Status
        let message: String
    }

    static func test(hostAlias: String, configPath: String? = SSHConfigPathResolver.preferredConfigPath) async -> Result {
        let trimmed = hostAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Result(status: .failure, message: "未指定 SSH Host alias。")
        }

        let sshResult = await PorterSSH.runAsync(host: trimmed, remoteCommand: "/bin/true", configPath: configPath,
                                                 reuseConnection: false)
        if sshResult.wasCancelled {
            return Result(status: .failure, message: "连接测试已取消。")
        }

        if sshResult.exitCode != 0 {
            return Result(
                status: .failure,
                message: "SSH 失败：\(humanReadableProbeOutput(sshResult.output, fallback: "退出码 \(sshResult.exitCode)"))"
            )
        }

        let sftpResult = await PorterSFTPBatch.runAsync(host: trimmed, batchScript: "pwd\n", configPath: configPath)
        if sftpResult.wasCancelled {
            return Result(status: .failure, message: "连接测试已取消。")
        }

        if sftpResult.exitCode != 0 {
            return Result(
                status: .failure,
                message: "SSH 已通过；SFTP 失败：\(humanReadableProbeOutput(sftpResult.output, fallback: "退出码 \(sftpResult.exitCode)"))"
            )
        }

        let detail = sftpResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty {
            return Result(status: .success, message: "连接正常：SSH 与 SFTP 均可用。")
        }
        return Result(status: .success, message: "连接正常：SSH 与 SFTP 均可用（远端 pwd：\(detail.prefix(120))）。")
    }

    private static func humanReadableProbeOutput(_ output: String, fallback: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        let lines = trimmed.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let condensed = lines.prefix(4).joined(separator: " ")
        return condensed.count > 280 ? String(condensed.prefix(280)) + "…" : condensed
    }
}
