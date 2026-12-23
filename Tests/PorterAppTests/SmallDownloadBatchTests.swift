import Foundation
import Testing
@testable import PorterCore
@testable import PorterApp

struct SmallDownloadBatchTests {
    private func item(_ name: String, destination: URL, size: UInt64? = 10, marker: String = "-") -> BrowserDownloadRequest {
        let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
            kindLabel: "", fileTypeMarker: marker, isDirectory: marker == "d", navigable: false, sortKey: "", byteSize: size)
        return BrowserDownloadRequest(host: "fixture", configPath: nil, entry: entry, remotePath: name, destination: destination)
    }

    @Test func stopsAtUnsafeItemsAndBatchLimit() throws {
        let dst = FileManager.default.temporaryDirectory
        let many = (0..<100).map { item("file-\($0)", destination: dst) }
        #expect(SmallDownloadBatch(many[...], isBusy: { _ in false })?.count == 64)
        #expect(SmallDownloadBatch(many[...], isBusy: { $0.entry.name == "file-3" })?.count == 3)
        for boundary in [item("large", destination: dst, size: 262145), item("unknown", destination: dst, size: nil),
                         item("dir", destination: dst, marker: "d"), item("link", destination: dst, marker: "l"),
                         item("line\nbreak", destination: dst), item("other", destination: dst.appendingPathComponent("other"))] {
            let group = [many[0], boundary, many[1]]
            #expect(SmallDownloadBatch(group[...], isBusy: { _ in false }) == nil)
        }
    }

    @Test func localSFTPReportsOnlyAttemptedDownloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dst = root.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["quoted '\" * ? [ ] $ ; ~", "missing", "untouched"].map { root.appendingPathComponent($0) }
        for url in [urls[0], urls[2]] { try Data("content".utf8).write(to: url) }
        let requests = urls.map { item($0.path, destination: dst) }
        let group = try #require(SmallDownloadBatch(requests[...], isBusy: { _ in false }))
        let result = await PorterSFTPBatch.runProgressProcess(arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: group.batch.script, cancellation: nil, currentFile: nil, expectedBytes: nil, onProgress: { _ in })
        let outcomes = group.outcomes(exitCode: result.exitCode, output: result.output, cancelled: false)
        #expect(outcomes.map(\.succeeded) == [true, false])
        #expect(group.outcomes(exitCode: 0, output: result.output, cancelled: true).map(\.wasCancelled) == [false, true])
        #expect(try Data(contentsOf: dst.appendingPathComponent(urls[0].lastPathComponent)) == Data("content".utf8))
        #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("untouched").path))
    }

    @Test @MainActor func batchedHistoryPersistsNewestHundredInReverseOrder() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = TransferHistoryStore(defaults: defaults)
        let items = (0..<128).map { i in
            TransferHistoryRecord(host: "fixture", operation: .download, remotePath: "/item-\(i)",
                localPath: "item-\(i)", outcome: .success, message: "")
        }
        history.add(contentsOf: Array(items.prefix(64)))
        history.add(contentsOf: Array(items.suffix(64)))
        #expect(TransferHistoryStore(defaults: defaults).records == Array(items.suffix(100).reversed()))
    }
}
