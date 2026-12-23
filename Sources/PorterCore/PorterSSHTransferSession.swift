import Darwin
import Foundation

/// A private OpenSSH transport shared by equivalent command and transfer sessions.
/// Existing user multiplexing settings are left untouched.
public final class PorterSSHTransferSession: Sendable {
    private let host: String
    private let configPath: String?
    private let directory: String
    private let socket: String

    init?(host: String, configPath: String?) {
        var template = Array("/tmp/porter-ssh-XXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else { return nil }
        directory = String(cString: path)
        socket = directory + "/s"
        self.host = host
        self.configPath = configPath
    }

    /// No connection is opened by the probe. Probe failures simply retain ordinary SFTP behavior.
    /// OpenSSH reports explicit `ControlMaster no` identically to its default; both are eligible
    /// when ControlPath and ControlPersist also retain their defaults.
    static func shouldManage(effectiveConfiguration: String) -> Bool {
        var settings: [String: String] = [:]
        for line in effectiveConfiguration.split(separator: "\n") {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if parts.count == 2 { settings[String(parts[0]).lowercased()] = String(parts[1]).lowercased() }
        }
        return ["false", "no"].contains(settings["controlmaster"] ?? "")
            && ["none", ""].contains(settings["controlpath"] ?? "")
            && ["0", "no", "false"].contains(settings["controlpersist"] ?? "")
    }

    // Match command/sessiontype can change not only the endpoint but also its proxy,
    // credentials and host-key policy. Compare all settings, including repeated values,
    // rather than maintaining an incomplete allowlist of connection-identity fields.
    static func canShareConnection(masterConfiguration: String, sftpConfiguration: String) -> Bool {
        guard shouldManage(effectiveConfiguration: masterConfiguration),
              shouldManage(effectiveConfiguration: sftpConfiguration),
              var master = parsedConfiguration(masterConfiguration),
              var sftp = parsedConfiguration(sftpConfiguration),
              master["sessiontype"] == ["none"], sftp["sessiontype"] == ["subsystem"] else { return false }
        // These flags describe the passenger's session, not the shared SSH transport.
        for key in ["sessiontype", "stdinnull", "forkafterauthentication", "requesttty"] {
            master.removeValue(forKey: key)
            sftp.removeValue(forKey: key)
        }
        return master == sftp
    }

    private static func parsedConfiguration(_ output: String) -> [String: [String]]? {
        let lines = output.split(separator: "\n")
        // runAsync retains the tail when output exceeds its limit. Reject a truncated
        // dump instead of comparing only the remaining settings (host is always first).
        guard lines.first?.hasPrefix("host ") == true else { return nil }
        var settings: [String: [String]] = [:]
        for line in lines {
            let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard fields.count == 2 else { return nil }
            settings[String(fields[0]), default: []].append(String(fields[1]))
        }
        for key in ["host", "hostname", "user", "port", "sessiontype", "controlmaster", "controlpersist"] {
            guard settings[key]?.count == 1 else { return nil }
        }
        return settings
    }

    private static let connectionArguments = [
        "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-o", "ClearAllForwardings=yes",
        "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no"
    ]

    static func configurationArguments(host: String, configPath: String?, forSFTP: Bool) -> [String] {
        // Do not force ControlMaster here: preserve any user-managed multiplexing
        // setting in either Match context so that shouldManage can reject it.
        SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath)
            + connectionArguments + ["-G"]
            + (forSFTP ? ["-s", "--", host, "sftp"] : ["-N", "-f", "--", host])
    }

    /// Keep authentication, jump hosts and host-key checks in system OpenSSH.
    public static func subsystemArguments(host: String, configPath: String?, session: PorterSSHTransferSession?) -> [String] {
        (session?.options(host: host, configPath: configPath) ?? [])
            + SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath)
            + connectionArguments + ["-T", "-s", "--", host, "sftp"]
    }

    private static let pool = SSHSessionPool()

    /// Bound shutdown latency even if a control socket is unresponsive.
    /// ControlPersist also expires orphaned masters after abnormal termination.
    public static func closeIdleSessions() {
        let group = DispatchGroup()
        for session in pool.takeIdle() {
            DispatchQueue.global(qos: .utility).async(group: group) { session.close() }
        }
        _ = group.wait(timeout: .now() + .milliseconds(150))
    }

    // Re-evaluate the actual command every time. Match clauses and Includes can change
    // the endpoint even when the alias and top-level config path are unchanged.
    static func acquire(host: String, configPath: String?, commandArguments: [String]?,
                        cancellation: PorterSubprocessCancellation?) -> PorterSSHTransferSession? {
        guard cancellation?.isCancelled != true else { return nil }
        let args = commandArguments.map { ["-G"] + $0 }
            ?? configurationArguments(host: host, configPath: configPath, forSFTP: true)
        let probe = PorterSubprocess.run(executable: "/usr/bin/ssh", arguments: args,
                                         cancellation: cancellation, outputLimit: 262_144)
        guard probe.exitCode == 0, !probe.wasCancelled,
              let identity = identity(configuration: probe.output, forSFTP: commandArguments == nil) else { return nil }
        let key = SSHSessionPool.Key(host: host, configPath: configPath, settings: identity)
        if let existing = pool.borrow(key) { return existing }

        if commandArguments == nil {
            // SFTP forces ControlMaster=no and needs an explicitly started master.
            let master = PorterSubprocess.run(executable: "/usr/bin/ssh",
                arguments: configurationArguments(host: host, configPath: configPath, forSFTP: false),
                cancellation: cancellation, outputLimit: 262_144)
            guard master.exitCode == 0, !master.wasCancelled,
                  canShareConnection(masterConfiguration: master.output, sftpConfiguration: probe.output)
            else { return nil }
        }
        guard let session = pool.reserve(key) else { return nil }
        if commandArguments == nil {
            let result = PorterSubprocess.run(executable: "/usr/bin/ssh", arguments: session.masterArguments,
                cancellation: cancellation, outputLimit: 4096)
            guard result.exitCode == 0, !result.wasCancelled, session.hasSocket else {
                pool.release(session, discard: true)
                return nil
            }
        }
        return session
    }

    static func identity(configuration: String, forSFTP: Bool) -> [String: [String]]? {
        guard shouldManage(effectiveConfiguration: configuration),
              var fields = parsedConfiguration(configuration),
              fields["sessiontype"] == [forSFTP ? "subsystem" : "default"],
              fields["localforward"] == nil, fields["remoteforward"] == nil,
              fields["remotecommand"] == nil, fields["localcommand"] == nil,
              fields["forwardagent"] == ["no"], fields["forwardx11"] == ["no"],
              fields["permitlocalcommand"] == ["no"], fields["tunnel"] == ["false"],
              fields["forkafterauthentication"] == ["no"] else { return nil }
        for key in ["sessiontype", "clearallforwardings", "stdinnull", "requesttty"] {
            fields.removeValue(forKey: key)
        }
        return fields
    }

    static func release(_ session: PorterSSHTransferSession?) {
        if let session { pool.release(session) }
    }

    public static func withSession<T: Sendable>(
        enabled: Bool, host: String, configPath: String?,
        cancellation: PorterSubprocessCancellation? = nil,
        operation: @Sendable (PorterSSHTransferSession?) async -> T
    ) async -> T {
        guard enabled, !Task.isCancelled, cancellation?.isCancelled != true else { return await operation(nil) }
        let token = cancellation ?? PorterSubprocessCancellation()
        let session = await withTaskCancellationHandler {
            await PorterSubprocess.blocking {
                acquire(host: host, configPath: configPath, commandArguments: nil, cancellation: token)
            }
        } onCancel: { token.cancel() }
        defer { release(session) }
        return await operation(session)
    }

    static func withPreparedSession<T: Sendable>(_ session: PorterSSHTransferSession?,
        operation: @Sendable (PorterSSHTransferSession?) async -> T
    ) async -> T {
        let result = await operation(session)
        if let session {
            // Detached cleanup must not inherit cancellation from the transfer task.
            await PorterSubprocess.blocking { session.close() }
        }
        return result
    }

    var masterArguments: [String] {
        options(host: host, configPath: configPath)
            + SSHConfigPathResolver.commandLineArguments(forConfigPath: configPath)
            + Self.connectionArguments + ["-M", "-N", "-f", "--", host]
    }

    func options(host: String, configPath: String?) -> [String] {
        guard host == self.host, configPath == self.configPath else { return [] }
        return ["-o", "ControlMaster=auto", "-o", "ControlPersist=60", "-o", "ControlPath=\(socket)"]
    }

    fileprivate var hasSocket: Bool { FileManager.default.fileExists(atPath: socket) }

    func close() {
        defer { try? FileManager.default.removeItem(atPath: directory) }
        guard FileManager.default.fileExists(atPath: socket) else { return }
        let cancellation = PorterSubprocessCancellation()
        let timeout = DispatchWorkItem { cancellation.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timeout)
        defer { timeout.cancel() }
        _ = PorterSubprocess.run(executable: "/usr/bin/ssh",
            arguments: ["-F", "/dev/null", "-S", socket, "-O", "exit", "--", host],
            cancellation: cancellation, outputLimit: 4096)
    }
}

/// Only the map and lease counters are locked. No network or subprocess work under lock.
final class SSHSessionPool: @unchecked Sendable {
    struct Key: Hashable {
        let host: String
        let configPath: String?
        let settings: [String: [String]]
    }

    private struct Entry {
        let session: PorterSSHTransferSession
        var borrowers = 1
        var idleSince: DispatchTime?
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private let capacity: Int
    private let idleTimeout: TimeInterval

    init(capacity: Int = 8, idleTimeout: TimeInterval = 60) {
        self.capacity = capacity
        self.idleTimeout = idleTimeout
    }

    func borrow(_ key: Key) -> PorterSSHTransferSession? {
        lock.withLock {
            guard var entry = entries[key], entry.session.hasSocket else { return nil }
            entry.borrowers += 1
            entry.idleSince = nil
            entries[key] = entry
            return entry.session
        }
    }

    // A concurrent cold start falls back to regular OpenSSH rather than waiting
    // for another request's authentication or sharing its cancellation token.
    func reserve(_ key: Key) -> PorterSSHTransferSession? {
        lock.withLock {
            if let entry = entries[key] {
                guard entry.borrowers == 0, !entry.session.hasSocket else { return nil }
                entries.removeValue(forKey: key)
                DispatchQueue.global(qos: .utility).async { entry.session.close() }
            }
            guard entries.count < capacity,
                  let session = PorterSSHTransferSession(host: key.host, configPath: key.configPath) else { return nil }
            entries[key] = Entry(session: session)
            return session
        }
    }

    func release(_ session: PorterSSHTransferSession, discard: Bool = false) {
        let close = lock.withLock {
            guard let key = entries.first(where: { $0.value.session === session })?.key,
                  var entry = entries[key] else { return false }
            entry.borrowers -= 1
            if entry.borrowers == 0 {
                if discard || !session.hasSocket {
                    entries.removeValue(forKey: key)
                    return true
                }
                let now = DispatchTime.now()
                entry.idleSince = now
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: now + idleTimeout) { [weak self] in
                    for idle in self?.takeIdle(before: now) ?? [] { idle.close() }
                }
            }
            entries[key] = entry
            return false
        }
        if close { session.close() }
    }

    func takeIdle(before cutoff: DispatchTime = .now()) -> [PorterSSHTransferSession] {
        lock.withLock {
            let expired = entries.filter { ($0.value.idleSince ?? .distantFuture) <= cutoff }
            for key in expired.keys { entries.removeValue(forKey: key) }
            return expired.values.map(\.session)
        }
    }
}
