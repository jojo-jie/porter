import Foundation

/// Classifies diagnostic output without discarding the original error.
public struct RemoteConnectionIssue: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case authentication, hostKey, resolution, timeout, refused, subsystem, permission, unknown }
    public let kind: Kind
    public let title: String
    public let guidance: String

    public static func classify(_ output: String) -> Self {
        let text = output.lowercased()
        if text.contains("host key verification failed") || text.contains("remote host identification has changed") {
            return Self(kind: .hostKey, title: "主机身份校验失败", guidance: "请先核对服务器指纹与 known_hosts 记录，确认主机身份后再重试。")
        }
        if text.contains("permission denied (publickey") || text.contains("authentication failed") || text.contains("too many authentication failures") {
            return Self(kind: .authentication, title: "SSH 身份验证失败", guidance: "检查此主机的 User、IdentityFile 和 SSH Agent；Porter 的批量传输需要免交互认证。")
        }
        if text.contains("could not resolve hostname") || text.contains("name or service not known") || text.contains("nodename nor servname") {
            return Self(kind: .resolution, title: "无法解析主机地址", guidance: "检查 SSH 配置中的 HostName，以及网络、DNS 或 VPN 是否可用。")
        }
        if text.contains("timed out") || text.contains("operation timeout") || text.contains("no route to host") || text.contains("network is unreachable") {
            return Self(kind: .timeout, title: "无法连接到主机", guidance: "检查网络或 VPN、主机是否在线，以及端口和防火墙设置，然后重试。")
        }
        if text.contains("connection refused") {
            return Self(kind: .refused, title: "主机拒绝连接", guidance: "检查 SSH 端口是否正确，以及服务器上的 SSH 服务是否已启动。")
        }
        if text.contains("subsystem request failed") {
            return Self(kind: .subsystem, title: "SFTP 服务不可用", guidance: "SSH 已连接，但服务器未提供 SFTP 子系统；请检查服务器的 SFTP 配置。")
        }
        if text.contains("permission denied") {
            return Self(kind: .permission, title: "访问被拒绝", guidance: "检查登录身份与目标目录的读写权限；原始错误可帮助判断失败发生在认证还是文件操作阶段。")
        }
        return Self(kind: .unknown, title: "远端操作失败", guidance: "查看下方原始错误，检查 SSH 配置后重试。")
    }
}
