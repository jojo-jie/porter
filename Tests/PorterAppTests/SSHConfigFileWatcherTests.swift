import Foundation
import Testing
@testable import PorterApp

@MainActor
struct SSHConfigFileWatcherTests {
    @Test func observesAtomicReplacementCreationAndStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config")
        var changes = 0
        let watcher = SSHConfigFileWatcher { changes += 1 }
        defer { watcher.stop() }
        watcher.watch(configURL: config)

        try "Host example\n".write(to: config, atomically: true, encoding: .utf8)
        try await waitUntil { changes > 0 }
        var previous = changes
        try "Host replacement\n".write(to: config, atomically: true, encoding: .utf8)
        try await waitUntil { changes > previous }
        previous = changes
        try "Host second-save\n".write(to: config, atomically: true, encoding: .utf8)
        try await waitUntil { changes > previous }
        previous = changes
        try FileManager.default.removeItem(at: config)
        try await waitUntil { changes > previous }
        previous = changes
        try "Host recreated\n".write(to: config, atomically: true, encoding: .utf8)
        try await waitUntil { changes > previous }

        watcher.stop()
        previous = changes
        try "Host stopped\n".write(to: config, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(400))
        #expect(changes == previous)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<60 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition(), "Expected a filesystem change notification")
    }
}
