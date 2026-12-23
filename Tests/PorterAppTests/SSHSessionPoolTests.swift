import Foundation
import Testing
@testable import PorterCore

struct SSHSessionPoolTests {
    @Test func realCommandAndSubsystemProbesShareOnlyEquivalentTargets() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        try """
        Host fixture
          HostName default.example.invalid
        Match command special
          Port 2222
        Match command forwarded
          LocalForward 12345 example.invalid:22
        Match command custom
          ControlPath /tmp/user-owned
        """.write(to: config, atomically: true, encoding: .utf8)
        func commandIdentity(_ command: String) async -> [String: [String]]? {
            let result = await PorterSubprocess.runAsync(executable: "/usr/bin/ssh",
                arguments: ["-G", "-F", config.path, "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "--", "fixture", command])
            return PorterSSHTransferSession.identity(configuration: result.output, forSFTP: false)
        }
        let subsystem = await PorterSubprocess.runAsync(executable: "/usr/bin/ssh",
            arguments: PorterSSHTransferSession.configurationArguments(host: "fixture", configPath: config.path, forSFTP: true))
        let expected = try #require(PorterSSHTransferSession.identity(configuration: subsystem.output, forSFTP: true))
        #expect(await commandIdentity("ordinary") == expected)
        #expect(await commandIdentity("special")?["port"] == ["2222"])
        #expect(await commandIdentity("forwarded") == nil)
        #expect(await commandIdentity("custom") == nil)
    }

    @Test func borrowersAreIsolatedAndIdleCleanupSkipsActiveSessions() throws {
        let pool = SSHSessionPool(capacity: 1)
        let host = "fixture.invalid"
        let key = SSHSessionPool.Key(host: host, configPath: nil, settings: ["port": ["22"]])
        let session = try #require(pool.reserve(key))
        defer { session.close() }
        #expect(pool.borrow(key) == nil)
        #expect(pool.reserve(key) == nil)
        let socket = try #require(session.options(host: host, configPath: nil).last)
            .replacingOccurrences(of: "ControlPath=", with: "")
        // Simulate the master's published path without opening a network connection.
        try Data().write(to: URL(fileURLWithPath: socket))
        pool.release(session)
        #expect(pool.borrow(key) === session)
        #expect(pool.borrow(.init(host: host, configPath: "/tmp/elsewhere", settings: key.settings)) == nil)
        #expect(pool.borrow(.init(host: host, configPath: nil, settings: ["port": ["2222"]])) == nil)
        #expect(pool.takeIdle().isEmpty)
        #expect(FileManager.default.fileExists(atPath: socket))
        let staleDeadline = DispatchTime.now()
        pool.release(session)
        #expect(pool.takeIdle(before: staleDeadline).isEmpty)
        try FileManager.default.removeItem(atPath: socket)
        #expect(pool.borrow(key) == nil)
        let replacement = try #require(pool.reserve(key))
        #expect(replacement !== session)
        pool.release(replacement)
    }
}
