import Foundation
import Testing
@testable import PorterApp
@testable import PorterCore

struct SmallFileBatchTests {
    @Test func batchInputsRejectCRLF() {
        #expect(throws: PorterSFTPBatch.ScriptError.unsupportedPath) {
            try PorterSFTPBatch.buildUploadScript(remoteDirectory: "/target", localAbsolutePath: "/tmp/a\r\nb", isDirectory: false)
        }
    }

    private actor Calls {
        var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    @Test func realBatchStopsAtFailureAndContinuesWithUntouchedSuffix() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("target dir")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["empty", "space ' \" [1]*?", "vanished", "last $;"].map { root.appendingPathComponent($0) }
        for (index, file) in files.enumerated() { try Data(repeating: 5, count: index).write(to: file) }
        let calls = Calls()
        let outcome = await Uploader.upload(fileURLs: files, host: "fixture", remotePath: destination.path,
            conflictStrategy: .overwrite, configPath: nil, transfer: { request, report in
                if await calls.next() == 1 { try? FileManager.default.removeItem(at: files[2]) }
                let result = await PorterSFTPBatch.runProgressProcess(
                    arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
                    batchScript: request.script, cancellation: nil, currentFile: request.name,
                    expectedBytes: request.expectedBytes, onProgress: report)
                return Uploader.TransferResult(exitCode: result.exitCode, output: result.output, wasCancelled: result.wasCancelled)
            }, batchSize: 64)
        #expect(await calls.count == 2)
        #expect(outcome.failedFileURLs == [files[2]])
        #expect(outcome.result.detail?.contains("# porter-") == false)
        for file in [files[0], files[1], files[3]] {
            let uploaded = try Data(contentsOf: destination.appendingPathComponent(file.lastPathComponent))
            #expect(try uploaded == Data(contentsOf: file))
        }
    }

    @Test func cancellationKeepsConfirmedPrefixOutOfRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<5).map { root.appendingPathComponent("item-\($0)") }
        for file in files { try Data([1]).write(to: file) }
        let destination = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let result = await Uploader.upload(fileURLs: files, host: "fixture", remotePath: destination.path,
            conflictStrategy: .overwrite, configPath: nil, transfer: { request, _ in
                let executed = request.script.split(separator: "\n").prefix(5).joined(separator: "\n") + "\n"
                let result = await PorterSFTPBatch.runProgressProcess(
                    arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
                    batchScript: executed, cancellation: nil, currentFile: request.name,
                    expectedBytes: request.expectedBytes, onProgress: { _ in })
                #expect(result.exitCode == 0)
                return Uploader.TransferResult(exitCode: result.exitCode, output: result.output, wasCancelled: true)
            }, batchSize: 3)
        #expect(result.wasCancelled)
        #expect(result.failedFileURLs == Array(files.dropFirst(2)))
    }
}
