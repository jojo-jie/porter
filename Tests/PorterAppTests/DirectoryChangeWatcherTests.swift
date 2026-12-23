import Foundation
import Testing
@testable import PorterApp

@MainActor
struct DirectoryChangeWatcherTests {
    @MainActor
    private final class Changes {
        var count = 0
    }

    @Test func backgroundFilesystemEventsCanHopToMainActor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let changes = Changes()
        let watcher = try #require(DirectoryChangeWatcher(directoryURL: directory) {
            Task { @MainActor in changes.count += 1 }
        })
        defer { withExtendedLifetime(watcher) {} }
        let file = directory.appendingPathComponent("local-edit.txt")

        try "first save".write(to: file, atomically: true, encoding: .utf8)
        try await waitUntil { changes.count > 0 }
        let previous = changes.count
        try "atomic replacement".write(to: file, atomically: true, encoding: .utf8)
        try await waitUntil { changes.count > previous }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<60 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition(), "Expected a local edit directory event")
    }
}
