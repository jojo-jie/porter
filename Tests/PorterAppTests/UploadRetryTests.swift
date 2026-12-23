import Foundation
import Testing
@testable import PorterApp
@testable import PorterCore

struct UploadRetryTests {
    @Test func conflictsDistinguishRemoteFilesFromSameBatchDuplicates() {
        let files = ["/tmp/source-a/report", "/tmp/source-b/report", "/tmp/source-c/existing", "/tmp/source-c/new"]
            .map { URL(fileURLWithPath: $0) }
        let check = Uploader.resolveConflicts(fileURLs: files, existence: [false, false, true, false])
        #expect(check.result.succeeded)
        #expect(check.conflictingNames == ["existing", "report"])
        #expect(check.existingRemoteNames == ["existing"])
        #expect(Uploader.resolveConflicts(fileURLs: files, existence: [false, false, nil, false]).result.succeeded == false)
    }

    @Test func onlyFailedItemsAreReturnedAndRemainingItemsContinue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["first", "failed", "last"].map { root.appendingPathComponent($0) }
        for file in files { try Data([1, 2, 3]).write(to: file) }
        let outcome = await Uploader.upload(fileURLs: files, host: "unused-example", remotePath: "/target", conflictStrategy: .overwrite,
            configPath: nil, transfer: { request, report in
                if request.name == "failed" { return Uploader.TransferResult(exitCode: 1, output: "Permission denied", wasCancelled: false) }
                report(SFTPTransferProgress(currentFile: request.name, transferredBytes: 3, totalBytes: 3, bytesPerSecond: nil, estimatedTimeRemaining: nil))
                return Uploader.TransferResult(exitCode: 0, output: "", wasCancelled: false)
            })
        #expect(outcome.failedFileURLs == [files[1]])
        #expect(outcome.message.contains("first, last"))
        #expect(outcome.result.detail?.contains("Permission denied") == true)
    }

    @Test func cancellationReturnsCurrentAndUnattemptedItemsOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["first", "cancelled", "last"].map { root.appendingPathComponent($0) }
        for file in files { try Data([1]).write(to: file) }
        let result = await Uploader.upload(fileURLs: files, host: "unused-example", remotePath: "/target", conflictStrategy: .overwrite,
            configPath: nil, transfer: { request, _ in
                Uploader.TransferResult(exitCode: request.name == "first" ? 0 : 130, output: "", wasCancelled: request.name != "first")
            })
        #expect(result.wasCancelled)
        #expect(result.failedFileURLs == Array(files.dropFirst()))
    }

    @Test func localTotalsIncludeHiddenFilesAndTreatSymlinkTotalsAsUnknown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(".hidden")
        try Data(repeating: 1, count: 7).write(to: file)
        #expect(Uploader.localByteCount(root) == 7)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: file)
        #expect(Uploader.localByteCount(root) == nil)
    }
}
