import Foundation
import PorterCore
import Testing
@testable import PorterApp

/// Scripts/test-transfer.py supplies a private localhost server and disposable keys.
struct EngineIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PORTER_ENGINE_FIXTURE"] != nil))
    func rustRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["PORTER_ENGINE_FIXTURE"]), isDirectory: true)
        let config = root.appendingPathComponent("config").path
        let helper = URL(fileURLWithPath: try #require(env["PORTER_ENGINE_HELPER"]))
        let rust = RustTransfer.Configuration(helper: helper, concurrency: 8)
        let names = try String(contentsOf: root.appendingPathComponent("names"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        let files = names.map { root.appendingPathComponent($0) }
        let destination = root.appendingPathComponent("downloads")
        let requests = try files.map { url in
            let size = try Data(contentsOf: url).count
            let entry = RemoteListingEntry(name: url.lastPathComponent, permissions: "", modifiedDisplay: "", sizeDisplay: "",
                kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: UInt64(size))
            return BrowserDownloadRequest(host: "fixture", configPath: config, entry: entry,
                remotePath: "/" + entry.name, destination: destination)
        }
        defer { PorterSSHTransferSession.closeIdleSessions() }
        let upload = await Uploader.upload(fileURLs: files, host: "fixture", remotePath: "/",
            conflictStrategy: .overwrite, configPath: config, rust: rust)
        try #require(upload.result.succeeded, "\(upload.message) \(upload.result.detail ?? "")")
        #expect(upload.summary?.metrics?.engineLabel == "Rust · 最多 8 路")
        #expect(upload.summary?.metrics?.fallbackReason == nil)
        #expect(upload.summary?.succeeded == names.count)
        let conflict = await Uploader.upload(fileURLs: [files[0]], host: "fixture", remotePath: "/",
            conflictStrategy: .overwrite, configPath: config, rust: rust)
        #expect(conflict.summary?.failed == 1)
        #expect(conflict.failedFileURLs == [files[0]])
        let results = await PorterSSHTransferSession.withSession(enabled: true, host: "fixture", configPath: config) { session in
            await RemoteDownloader.downloadAll(requests, session: session, rust: rust)
        }
        for (file, result) in zip(files, results) {
            try #require(result.succeeded, "\(result.message) \(result.detail ?? "")")
            let saved = destination.appendingPathComponent(file.lastPathComponent)
            #expect(try Data(contentsOf: saved) == Data(contentsOf: file))
        }
        try await checkAutomaticDownloads(Array(requests.prefix(4)), root: root, helper: helper)
        let existing = await RemoteDownloader.downloadAll([requests[0]], session: nil, rust: rust)
        #expect(existing.first?.succeeded == false)
        try await checkParallelConflict(Array(requests.prefix(2)), config: config)

        // Empty uploads must stay with OpenSSH even in a Rust wave.
        do {
            let size = 0
            let file = root.appendingPathComponent("compat-\(size)")
            let data = Data(repeating: 42, count: size)
            try data.write(to: file)
            let sent = await Uploader.upload(fileURLs: [file], host: "fixture", remotePath: "/",
                conflictStrategy: .overwrite, configPath: config, rust: rust)
            try #require(sent.result.succeeded, "\(sent.message) \(sent.result.detail ?? "")")
            #expect(sent.summary?.metrics?.engineLabel == "OpenSSH")
            #expect(sent.summary?.metrics?.fallbackReason != nil)
            #expect(try Data(contentsOf: root.appendingPathComponent("dest/" + file.lastPathComponent)) == data)
        }
        // Exercise an explicit, pre-write capability refusal and check the
        // recorded route against the OpenSSH transfer which actually ran.
        let refusal = root.appendingPathComponent("refuse")
        try "#!/bin/sh\ncat >/dev/null\necho FALLBACK\nexit 78\n".write(to: refusal, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: refusal.path)
        try await checkDownloadFallback(Array(requests.prefix(2)), root: root, helper: refusal)
        let small = root.appendingPathComponent("compat-fallback")
        try Data([2]).write(to: small)
        let fallback = await Uploader.upload(fileURLs: [small], host: "fixture", remotePath: "/",
            conflictStrategy: .overwrite, configPath: config, rust: .init(helper: refusal, concurrency: 8))
        #expect(fallback.result.succeeded)
        #expect(fallback.summary?.metrics?.engineLabel == "OpenSSH")
        #expect(fallback.summary?.metrics?.fallbackReason?.contains("硬链接") == true)
        #expect(try Data(contentsOf: root.appendingPathComponent("dest/compat-fallback")) == Data([2]))
        let overwrite = root.appendingPathComponent("compat-0")
        try Data([1]).write(to: overwrite)
        let replaced = await Uploader.upload(fileURLs: [overwrite], host: "fixture", remotePath: "/",
            conflictStrategy: .overwrite, configPath: config, rust: rust, parallelism: 1)
        #expect(replaced.result.succeeded)
        #expect(replaced.summary?.metrics?.fallbackReason?.contains("覆盖") == true)
        #expect(try Data(contentsOf: root.appendingPathComponent("dest/compat-0")) == Data([1]))
    }

    @MainActor
    private func checkAutomaticDownloads(_ requests: [BrowserDownloadRequest], root: URL, helper: URL) async throws {
        // The fixture starts with two small files, a large file and a single 256 KiB file.
        let destination = root.appendingPathComponent("automatic-downloads")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let items = requests.map {
            BrowserDownloadRequest(host: $0.host, configPath: $0.configPath, entry: $0.entry,
                remotePath: $0.remotePath, destination: destination)
        }
        var routes = [DownloadRoute?]()
        let results = await RemoteDownloader.downloadAll(items, session: nil,
            onRoute: { routes.append($0) }, rust: .init(helper: helper, concurrency: 8, automatic: true))
        try #require(results.count == 4 && results.allSatisfy(\.succeeded))
        #expect(routes.map { $0?.engine } == ["Rust · 最多 8 路", "OpenSSH", "OpenSSH"])
        let reasons = routes.compactMap { $0?.reason }
        #expect(reasons.isEmpty)
        for item in items {
            let name = item.entry.name
            #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == Data(contentsOf: root.appendingPathComponent(name)))
        }
    }

    @MainActor
    private func checkDownloadFallback(_ requests: [BrowserDownloadRequest], root: URL, helper: URL) async throws {
        let destination = root.appendingPathComponent("fallback-downloads")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let items = requests.map {
            BrowserDownloadRequest(host: $0.host, configPath: $0.configPath, entry: $0.entry,
                remotePath: $0.remotePath, destination: destination)
        }
        var routes = [DownloadRoute?]()
        let results = await RemoteDownloader.downloadAll(items, session: nil,
            onRoute: { routes.append($0) }, onResults: { _, local in #expect(local.isEmpty) },
            rust: .init(helper: helper, concurrency: 8))
        #expect(routes.map { $0?.engine } == ["Rust · 最多 8 路", "OpenSSH"])
        #expect(routes.compactMap { $0?.reason }.count == 1)
        try #require(results.map(\.succeeded) == [true, true])
        for item in items {
            let name = item.entry.name
            #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == Data(contentsOf: root.appendingPathComponent(name)))
        }
    }

    @MainActor
    private func checkParallelConflict(_ requests: [BrowserDownloadRequest], config: String) async throws {
        let paths = requests.map { $0.destination.appendingPathComponent($0.entry.name) }
        for path in paths { try FileManager.default.removeItem(at: path) }
        await PorterSSHTransferSession.withSession(enabled: true, host: "fixture", configPath: config) { @MainActor session in
            #expect(session != nil)
            var routes = [DownloadRoute?]()
            var local = Set<Int>()
            let results = await RemoteDownloader.downloadAll(requests, session: session,
                onRoute: { routes.append($0) }, onStart: { _, _ in
                    // Another application creates a target after scheduling but before staging.
                    do { try Data([7]).write(to: paths[1], options: .withoutOverwriting) }
                    catch { Issue.record(error) }
                }, onResults: { _, failures in local.formUnion(failures) }, rust: nil)
            #expect(results.map(\.succeeded) == [true, false])
            #expect(local == [1])
            #expect(routes.map { $0?.engine } == ["OpenSSH"])
        }
        #expect(try Data(contentsOf: paths[1]) == Data([7]))
    }
}
