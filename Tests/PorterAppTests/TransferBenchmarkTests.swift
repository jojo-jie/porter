import Foundation
import PorterCore
import Testing
@testable import PorterApp

/// Opt in via Scripts/benchmark-transfer.py, which provisions an isolated SSH server.
struct TransferBenchmarkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORTER_BENCH_FIXTURE"] != nil))
    func compareTransferEngines() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["PORTER_BENCH_FIXTURE"]))
        let helper = URL(fileURLWithPath: try #require(env["PORTER_BENCH_HELPER"]))
        let config = root.appendingPathComponent("config").path
        let destination = root.appendingPathComponent("downloads")
        let remote = root.appendingPathComponent("dest")
        defer { PorterSSHTransferSession.closeIdleSessions() }
        let ready = await PorterSSHTransferSession.withSession(enabled: true, host: "fixture", configPath: config) { $0 != nil }
        try #require(ready)
        for (count, size) in [(32, 4096), (1, 16 * 1024 * 1024)] {
            let files = (0..<count).map { root.appendingPathComponent("item-\(size)-\($0)") }
            let requests = files.map { file in
                let name = file.lastPathComponent
                let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
                    kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: UInt64(size))
                return BrowserDownloadRequest(host: "fixture", configPath: config, entry: entry,
                    remotePath: "/" + name, destination: destination)
            }
            for round in 1...3 {
                for useRust in [round != 2, round == 2] {
                    let rust = useRust ? RustTransfer.Configuration(helper: helper, concurrency: 8) : nil
                    let engine = useRust ? "Rust" : "OpenSSH"
                    let start = ProcessInfo.processInfo.systemUptime
                    let upload = await Uploader.upload(fileURLs: files, host: "fixture", remotePath: "/",
                        conflictStrategy: .overwrite, configPath: config, rust: rust)
                    let up = ProcessInfo.processInfo.systemUptime - start
                    try #require(upload.result.succeeded, "\(upload.message) \(upload.result.detail ?? "")")
                    try #require(upload.summary?.metrics?.engineLabel.hasPrefix(engine) == true)
                    let restart = ProcessInfo.processInfo.systemUptime
                    let results = await PorterSSHTransferSession.withSession(enabled: true, host: "fixture", configPath: config) { session in
                        await RemoteDownloader.downloadAll(requests, session: session, onRoute: { route in
                            #expect(route?.engine.hasPrefix(engine) == true)
                        }, rust: rust)
                    }
                    let down = ProcessInfo.processInfo.systemUptime - restart
                    try #require(results.count == count && results.allSatisfy(\.succeeded))
                    for file in files {
                        let source = try Data(contentsOf: file)
                        for folder in [remote, destination] {
                            let copy = folder.appendingPathComponent(file.lastPathComponent)
                            let received = try Data(contentsOf: copy)
                            try #require(received == source)
                            try FileManager.default.removeItem(at: copy)
                        }
                    }
                    print("BENCH", count, size, round, engine, up, down)
                }
            }
        }
    }
}
