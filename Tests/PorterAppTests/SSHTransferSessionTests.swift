import Foundation
import Testing
@testable import PorterCore

struct SSHTransferSessionTests {
    @Test(arguments: ["command sftp", "sessiontype subsystem"])
    func matchSpecificTargetsDisableReuseBeforeConnecting(_ condition: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config with spaces")
        let attemptedConnection = root.appendingPathComponent("connection-attempt")
        try """
        Match \(condition)
          HostName files.example.invalid
          User file-user
          Port 2222
        Match all
          HostName shell.example.invalid
          User shell-user
          Port 2223
          ProxyCommand /usr/bin/touch "\(attemptedConnection.path)"
        """.write(to: config, atomically: true, encoding: .utf8)
        let (master, sftp) = await configurations(at: config)
        #expect(master.exitCode == 0)
        #expect(sftp.exitCode == 0)
        #expect(master.output.contains("hostname shell.example.invalid"))
        #expect(sftp.output.contains("hostname files.example.invalid"))
        #expect(!PorterSSHTransferSession.canShareConnection(masterConfiguration: master.output, sftpConfiguration: sftp.output))
        let wasNil = await PorterSSHTransferSession.withSession(enabled: true, host: "fixture", configPath: config.path) { $0 == nil }
        #expect(wasNil)
        // A rejected configuration must not even attempt to start the transport.
        #expect(!FileManager.default.fileExists(atPath: attemptedConnection.path))
    }

    @Test func ordinaryConfigurationRemainsEligibleAndSubsystemMultiplexingIsPreserved() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let ordinary = "Host *\n  HostName example.invalid\n  User fixture\n  Port 2222\n"
        try ordinary.write(to: config, atomically: true, encoding: .utf8)
        let (master, sftp) = await configurations(at: config)
        #expect(master.exitCode == 0 && sftp.exitCode == 0)
        #expect(PorterSSHTransferSession.canShareConnection(masterConfiguration: master.output, sftpConfiguration: sftp.output))
        try (ordinary + "Match command sftp\n  ControlPath /tmp/user-managed-fixture\n").write(to: config, atomically: true, encoding: .utf8)
        let (customMaster, customSFTP) = await configurations(at: config)
        #expect(customMaster.exitCode == 0 && customSFTP.exitCode == 0)
        #expect(!PorterSSHTransferSession.canShareConnection(masterConfiguration: customMaster.output, sftpConfiguration: customSFTP.output))
    }

    @Test func comparisonPreservesCredentialsProxiesPoliciesAndRepeatedValueOrder() {
        let common = "host fixture\nhostname example.invalid\nuser fixture\nport 22\ncontrolmaster false\ncontrolpersist no\n"
        let master = common + "sessiontype none\nstdinnull yes\nforkafterauthentication yes\nrequesttty false\n"
        let sftp = common + "sessiontype subsystem\nstdinnull no\nforkafterauthentication no\nrequesttty auto\n"
        #expect(PorterSSHTransferSession.canShareConnection(masterConfiguration: master, sftpConfiguration: sftp))
        for (left, right) in [
            ("identityfile /tmp/Key", "identityfile /tmp/key"),
            ("identityfile /tmp/one\nidentityfile /tmp/two", "identityfile /tmp/two\nidentityfile /tmp/one"),
            ("proxyjump first.example.invalid", "proxyjump second.example.invalid"),
            ("stricthostkeychecking true", "stricthostkeychecking false"),
            ("certificatefile /tmp/first", "certificatefile /tmp/second")
        ] {
            #expect(!PorterSSHTransferSession.canShareConnection(masterConfiguration: master + left, sftpConfiguration: sftp + right))
        }
        #expect(!PorterSSHTransferSession.canShareConnection(masterConfiguration: master, sftpConfiguration: sftp.replacingOccurrences(of: "host fixture\n", with: "")))
        #expect(!PorterSSHTransferSession.canShareConnection(masterConfiguration: master, sftpConfiguration: sftp + "malformed"))
    }

    private func configurations(at config: URL) async -> (PorterSubprocess.Result, PorterSubprocess.Result) {
        let master = await PorterSubprocess.runAsync(executable: "/usr/bin/ssh",
            arguments: PorterSSHTransferSession.configurationArguments(host: "fixture", configPath: config.path, forSFTP: false))
        let sftp = await PorterSubprocess.runAsync(executable: "/usr/bin/ssh",
            arguments: PorterSSHTransferSession.configurationArguments(host: "fixture", configPath: config.path, forSFTP: true))
        return (master, sftp)
    }

    @Test func customMultiplexingIsNeverReplaced() {
        #expect(PorterSSHTransferSession.shouldManage(effectiveConfiguration: "controlmaster false\ncontrolpersist no\n"))
        #expect(PorterSSHTransferSession.shouldManage(effectiveConfiguration: "controlmaster no\ncontrolpath none\ncontrolpersist 0\n"))
        for configuration in [
            "controlmaster auto\ncontrolpersist no\n",
            "controlmaster false\ncontrolpersist 60\n",
            "controlmaster false\ncontrolpath /tmp/user-owned\ncontrolpersist no\n",
            "", "controlmaster false\n"
        ] {
            #expect(!PorterSSHTransferSession.shouldManage(effectiveConfiguration: configuration))
        }
    }

    @Test func privateSocketIsShortUniqueAndBoundToItsConnection() throws {
        let first = try #require(PorterSSHTransferSession(host: "example.invalid", configPath: "/tmp/example config"))
        let second = try #require(PorterSSHTransferSession(host: "example.invalid", configPath: "/tmp/example config"))
        defer { first.close(); second.close() }
        let options = first.options(host: "example.invalid", configPath: "/tmp/example config")
        #expect(options != second.options(host: "example.invalid", configPath: "/tmp/example config"))
        #expect(first.options(host: "other.invalid", configPath: "/tmp/example config").isEmpty)
        #expect(first.options(host: "example.invalid", configPath: "/tmp/other config").isEmpty)
        let socketOption = try #require(options.last)
        let socket = String(socketOption.dropFirst("ControlPath=".count))
        #expect(socket.utf8.count < 80)
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let args = PorterSFTPBatch.arguments(host: "example.invalid", configPath: "/tmp/example config", session: first)
        #expect(args.suffix(2) == ["--", "example.invalid"])
        #expect(args.contains("/tmp/example config"))
        #expect(args.contains(socketOption))
        #expect(first.masterArguments.contains("BatchMode=yes"))
        #expect(first.masterArguments.contains("ClearAllForwardings=yes"))
        #expect(first.masterArguments.suffix(5) == ["-M", "-N", "-f", "--", "example.invalid"])
        first.close()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func operationCleanupIsAwaitedAfterTaskCancellation() async throws {
        let session = try #require(PorterSSHTransferSession(host: "example.invalid", configPath: nil))
        let task = Task {
            await PorterSSHTransferSession.withPreparedSession(session) { session in
                withUnsafeCurrentTask { $0?.cancel() }
                return session?.options(host: "example.invalid", configPath: nil).last
            }
        }
        let socket = await task.value
        let path = try #require(socket).replacingOccurrences(of: "ControlPath=", with: "")
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path))
    }

    @Test func cancelledPreparationDoesNotCreateASession() async {
        let cancellation = PorterSubprocessCancellation()
        cancellation.cancel()
        let wasNil = await PorterSSHTransferSession.withSession(enabled: true,
            host: "example.invalid", configPath: nil, cancellation: cancellation) { $0 == nil }
        #expect(wasNil)
    }
}
