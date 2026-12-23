import Foundation
import PorterCore
import Testing
@testable import PorterApp

private func seconds(since start: ContinuousClock.Instant) -> Double {
    let elapsed = start.duration(to: .now).components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
}

@Test func measure() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["PORTER_BENCH_ROOT"])
    try #require(path.hasPrefix("/"))
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let config = root.appendingPathComponent("config").path
    try #require(FileManager.default.isReadableFile(atPath: config))
    let destination = root.appendingPathComponent("downloads", isDirectory: true)
    let raw = try String(contentsOf: root.appendingPathComponent("count"), encoding: .utf8)
    let count = try #require(Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
    try #require(count > 0)
    let urls = (0..<count).map { root.appendingPathComponent("item-\($0)") }
    let requests = urls.map { file in
        let name = file.lastPathComponent
        let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
            kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: 4096)
        return BrowserDownloadRequest(host: "fixture", configPath: config, entry: entry,
            remotePath: "/" + name, destination: destination)
    }

    PorterSSHTransferSession.closeIdleSessions()
    defer { PorterSSHTransferSession.closeIdleSessions() }
    let start = ContinuousClock.now
    let upload = await Uploader.upload(fileURLs: urls, host: "fixture", remotePath: "/",
        conflictStrategy: .overwrite, configPath: config)
    let up = seconds(since: start)
    try #require(upload.result.succeeded, "\(upload.message) \(upload.result.detail ?? "")")
    print("TIMEUP", up)

    PorterSSHTransferSession.closeIdleSessions()
    let restart = ContinuousClock.now
    let results = await PorterSSHTransferSession.withSession(enabled: true, host: "fixture",
        configPath: config) { session -> [RemoteOperationResult] in
        guard let session else { return [] }
        return await RemoteDownloader.downloadAll(requests, session: session)
    }
    let down = seconds(since: restart)
    try #require(results.count == count)
    for result in results {
        try #require(result.succeeded, "\(result.message) \(result.detail ?? "")")
    }
    print("TIMEDOWN", down)
}
