import Foundation
import Testing
@testable import PorterApp
@testable import PorterCore

struct DualUploadTests {
    private actor Recorder {
        var calls = [String]()
        var peak = 0
        var active = 0

        func run(_ name: String) async -> Int {
            active += 1
            peak = max(peak, active)
            calls.append(name)
            let invocation = calls.filter { $0 == name }.count
            try? await Task.sleep(for: .milliseconds(20))
            active -= 1
            return invocation
        }
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = [Int64]()
        func update(_ update: UploadProgressUpdate) {
            lock.withLock { bytes.append(update.transferredBytes ?? 0) }
        }
        var snapshots: [Int64] { lock.withLock { bytes } }
    }

    private func files(_ root: URL, _ names: [String]) throws -> [URL] {
        try names.map {
            let file = root.appendingPathComponent($0)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1,2,3]).write(to: file)
            return file
        }
    }

    @Test func overlappingLanesMergeProgressAndKeepFailedItemsInOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = try files(root, ["a","b","c","d"])
        let recorder = Recorder()
        let progress = Progress()
        let result = await Uploader.upload(fileURLs: urls, host: "fixture", remotePath: "/target",
            conflictStrategy: .overwrite, configPath: nil, onProgress: { progress.update($0) }, transfer: { request, report in
                _ = await recorder.run(request.name)
                let success = request.name == "b" || request.name == "d"
                if success {
                    report(SFTPTransferProgress(currentFile: request.name, transferredBytes: 3, totalBytes: 3,
                        bytesPerSecond: nil, estimatedTimeRemaining: nil))
                }
                return .init(exitCode: success ? 0 : 1, output: "", wasCancelled: false)
            }, parallelism: 2)
        #expect(await recorder.peak == 2)
        #expect(result.failedFileURLs == [urls[0], urls[2]])
        #expect(progress.snapshots.last == 6)
        #expect(progress.snapshots == progress.snapshots.sorted())
    }

    @Test func refusedChannelRetriesOnlyUnstartedWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = try files(root, ["a","b","c","d"])
        let recorder = Recorder()
        let result = await Uploader.upload(fileURLs: urls, host: "fixture", remotePath: "/target",
            conflictStrategy: .overwrite, configPath: nil, transfer: { request, _ in
                let attempt = await recorder.run(request.name)
                if request.name == "b" && attempt == 1 {
                    return .init(exitCode: 255, output: "mux_client_request_session: session request failed: Session open refused by peer", wasCancelled: false)
                }
                return .init(exitCode: 0, output: "", wasCancelled: false)
            }, parallelism: 2)
        #expect(result.result.succeeded)
        #expect(await recorder.calls.suffix(3) == ["b","c","d"])
        #expect(await recorder.calls.count == 5)
    }

    @Test func collidingTargetsStaySequential() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = try files(root, ["left/File","right/file"])
        let recorder = Recorder()
        _ = await Uploader.upload(fileURLs: urls, host: "fixture", remotePath: "/target",
            conflictStrategy: .overwrite, configPath: nil, transfer: { request, _ in
                _ = await recorder.run(request.name)
                return .init(exitCode: 0, output: "", wasCancelled: false)
            }, parallelism: 2)
        #expect(await recorder.peak == 1)
        #expect(await recorder.calls == ["File","file"])
    }

    @Test func cancelledLaneRetainsOtherLaneSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = try files(root, ["a","b","c","d"])
        let result = await Uploader.upload(fileURLs: urls, host: "fixture", remotePath: "/target",
            conflictStrategy: .overwrite, configPath: nil, transfer: { request, _ in
                let cancelled = request.name == "a"
                return .init(exitCode: cancelled ? 130 : 0, output: "", wasCancelled: cancelled)
            }, parallelism: 2)
        #expect(result.wasCancelled)
        #expect(result.failedFileURLs == [urls[0],urls[2],urls[3]])
    }
}
