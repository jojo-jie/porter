import Foundation

/// Non-interactive OpenSSH `ssh(1)` helpers (batch mode, merged stdout/stderr).
public enum PorterSSH {
    public static func run(
        host: String,
        remoteCommand: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        reuseConnection: Bool = true
    ) -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        let args = arguments(host: host, remoteCommand: remoteCommand, configPath: configPath)
        let session = reuseConnection ? PorterSSHTransferSession.acquire(host: host, configPath: configPath,
            commandArguments: args, cancellation: cancellation) : nil
        defer { PorterSSHTransferSession.release(session) }
        let result = PorterSubprocess.run(
            executable: "/usr/bin/ssh",
            arguments: (session?.options(host: host, configPath: configPath) ?? []) + args,
            cancellation: cancellation
        )
        return (result.exitCode, result.output, result.wasCancelled)
    }

    public static func runAsync(
        host: String,
        remoteCommand: String,
        cancellation: PorterSubprocessCancellation? = nil,
        configPath: String? = SSHConfigPathResolver.preferredConfigPath,
        reuseConnection: Bool = true
    ) async -> (exitCode: Int32, output: String, wasCancelled: Bool) {
        let token = cancellation ?? PorterSubprocessCancellation()
        return await withTaskCancellationHandler {
            await PorterSubprocess.blocking {
                run(host: host, remoteCommand: remoteCommand, cancellation: token, configPath: configPath,
                    reuseConnection: reuseConnection)
            }
        } onCancel: { token.cancel() }
    }

    private static func arguments(host: String, remoteCommand: String, configPath: String?) -> [String] {
        SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "--", host, remoteCommand]
    }
}
