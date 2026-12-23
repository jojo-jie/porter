import Foundation
import Testing
import PorterCore
@testable import PorterApp

struct DualDownloadTests {
    private func files(_ names: [String], destination: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) -> [BrowserDownloadRequest] {
        names.map { name in
            let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
                kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: 10)
            return BrowserDownloadRequest(host: "fixture", configPath: nil, entry: entry, remotePath: "/" + name, destination: destination)
        }
    }

    private actor Recorder {
        var active = 0
        var peak = 0
        var calls: [[Int]] = []
        func visit(_ slice: ArraySlice<BrowserDownloadRequest>) async {
            active += 1
            peak = max(active, peak)
            calls.append(Array(slice.indices))
            try? await Task.sleep(for: .milliseconds(20))
            active -= 1
        }
    }

    @Test func twoLanesRetryOnlyRefusedRequests() async {
        let requests = files(["alpha", "beta", "gamma", "delta"])
        let recorder = Recorder()
        let results = await RemoteDownloader.downloadAll(requests, session: nil, runner: { items, _, _ in
            await recorder.visit(items)
            if items.startIndex == 0, await recorder.calls.count == 2 {
                return [.subprocessFailure(prefix: "下载失败", exitCode: 255,
                    output: "mux_client_request_session: session request failed: Session open refused by peer")]
            }
            return items.map { RemoteOperationResult(status: .success, message: $0.entry.name) }
        })
        #expect(await recorder.peak == 2)
        #expect(await recorder.calls.sorted { $0[0] < $1[0] } == [[0, 1], [0, 1], [2, 3]])
        #expect(results.map(\.message) == requests.map { $0.entry.name })
    }

    @Test func cancellationRetainsCompletedLaneAndStopsPendingWork() async {
        let recorder = Recorder()
        let requests = files((0..<130).map { "file-\($0)" })
        let operation = Task {
            await RemoteDownloader.downloadAll(requests, session: nil, runner: { items, _, _ in
                await recorder.visit(items)
                if items.startIndex != 0 {
                    try? await Task.sleep(for: .seconds(5))
                    return [.init(status: .cancelled, message: "stopped")]
                }
                return items.map { RemoteOperationResult(status: .success, message: $0.entry.name) }
            })
        }
        for _ in 0..<200 {
            if await recorder.calls.count == 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        operation.cancel()
        let results = await operation.value
        #expect(results.prefix(64).allSatisfy { $0.succeeded })
        #expect(results.dropFirst(64).allSatisfy { $0.wasCancelled })
        #expect(await recorder.calls.count == 2)
    }

    @Test func aliasesAndDanglingSymlinksAreBarriers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("missing"))
        let aliases = files(["same", "SAME"], destination: dir)
        let links = files(["missing", "link"], destination: dir)
        #expect(await RemoteDownloader.independentPrefix(aliases[...]) == 1)
        #expect(await RemoteDownloader.independentPrefix(links[...]) == 1)
    }

    @Test func failedPrefixDoesNotRepeatSuccessfulLane() async {
        let recorder = Recorder()
        let requests = files(["a", "b", "c", "d"])
        let results = await RemoteDownloader.downloadAll(requests, session: nil, runner: { items, _, _ in
            await recorder.visit(items)
            if items.startIndex == 0 {
                return [.subprocessFailure(prefix: "下载失败", exitCode: 1, output: "permission denied")]
            }
            return items.map { RemoteOperationResult(status: .success, message: $0.entry.name) }
        })
        #expect(results.map(\.succeeded) == [false, true, true, true])
        #expect(await recorder.calls.sorted { $0[0] < $1[0] } == [[0, 1], [1], [2, 3]])
    }
}
