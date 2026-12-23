import Foundation
import Testing
@testable import PorterCore

struct SFTPTransferProgressTests {
    @Test func unsupportedDiagnosticsNeverClaimKnownPercentage() {
        let events = ProgressEvents()
        let reporter = SFTPProgressReporter(currentFile: "example", expectedBytes: 100, callback: { events.append($0) })
        _ = reporter.consume("debug3: future-client-format 100 bytes")
        reporter.finish()
        #expect(events.values.last?.hasByteProgress == false)
        #expect(events.values.last?.totalBytes == nil)
        #expect(events.values.last?.bytesPerSecond == nil)
        #expect(events.values.last?.estimatedTimeRemaining == nil)
    }

    @Test func countsAcknowledgedWritesAndReceivedRangesOnly() {
        var upload = SFTPProgressParser()
        let consumed1 = upload.consume("debug3: Sent message SSH2_FXP_WRITE I:6 O:0 S:32768")
        #expect(!consumed1)
        #expect(upload.transferredBytes == 0)
        upload.consume("debug3: SSH2_FXP_STATUS 0\r")
        let consumed2 = upload.consume("debug3: In write loop, ack for 6 32768 bytes at 0\r")
        #expect(consumed2)
        upload.consume("debug3: SSH2_FXP_STATUS 0\r")
        let consumed3 = upload.consume("debug3: In write loop, ack for 7 17 bytes at 32768")
        #expect(consumed3)
        #expect(upload.transferredBytes == 32785)
        upload.consume("debug3: SSH2_FXP_STATUS 4")
        let consumed4 = upload.consume("debug3: In write loop, ack for 8 65536 bytes at 32785")
        #expect(!consumed4)
        #expect(upload.transferredBytes == 32785)
        let consumed5 = upload.consume("debug3: In write loop, ack for 8 -5 bytes at 32785")
        #expect(!consumed5)
        var download = SFTPProgressParser()
        let consumed6 = download.consume("debug3: Received data 32768 -> 32784")
        #expect(consumed6)
        let consumed7 = download.consume("debug3: Received data 0 -> 32767")
        #expect(consumed7)
        #expect(download.transferredBytes == 32785)
        let consumed8 = download.consume("debug3: Received data 4 -> 2")
        #expect(!consumed8)
    }

    @Test func filenameChangesDoNotResetDirectoryByteCount() {
        var parser = SFTPProgressParser()
        parser.consume("debug2: sftp_upload: upload local \"/tmp/first file\" to remote \"/remote/first file\"")
        parser.consume("debug3: SSH2_FXP_STATUS 0")
        parser.consume("debug3: In write loop, ack for 6 12 bytes at 0")
        parser.consume("debug2: sftp_upload: upload local \"/tmp/second\" to remote \"/remote/second\"")
        parser.consume("debug3: SSH2_FXP_STATUS 0")
        parser.consume("debug3: In write loop, ack for 8 21 bytes at 0")
        #expect(parser.currentFile == "second")
        #expect(parser.transferredBytes == 33)
    }

    @Test func localSFTPReportsStreamingBytesAndPreservesLiteralPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        let download = root.appendingPathComponent("download")
        for directory in [source, destination, download] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let name = "sample [1]*? '$;~.dat"
        let file = source.appendingPathComponent(name)
        let payload = Data(repeating: 87, count: 262_144)
        try payload.write(to: file)
        let events = ProgressEvents()
        let result = await PorterSFTPBatch.runProgressProcess(
            arguments: ["-vvv", "-B", "32768", "-R", "1", "-l", "1024", "-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: try PorterSFTPBatch.buildUploadScript(remoteDirectory: destination.path, localAbsolutePath: file.path, isDirectory: false),
            cancellation: nil, currentFile: name, expectedBytes: Int64(payload.count), onProgress: { events.append($0) })
        #expect(result.exitCode == 0, "\(result.output)")
        #expect(!result.output.contains("debug3:"))
        #expect(events.values.contains { $0.transferredBytes > 0 && $0.transferredBytes < Int64(payload.count) })
        #expect(events.values.last?.transferredBytes == Int64(payload.count))
        #expect(events.values.last?.bytesPerSecond != nil)
        #expect(events.values.last?.estimatedTimeRemaining == 0)
        #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == payload)

        let received = ProgressEvents()
        let downloaded = await PorterSFTPBatch.runProgressProcess(
            arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: try PorterSFTPBatch.buildDownloadScript(remotePath: destination.appendingPathComponent(name).path,
                localDestinationDirectory: download.path, remoteIsDirectory: false),
            cancellation: nil, currentFile: name, expectedBytes: Int64(payload.count), onProgress: { received.append($0) })
        #expect(downloaded.exitCode == 0, "\(downloaded.output)")
        #expect(received.values.last?.transferredBytes == Int64(payload.count))
        #expect(try Data(contentsOf: download.appendingPathComponent(name)) == payload)
    }

    @Test func recursiveUploadsCountAllActualBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("tree")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 1, count: 17).write(to: source.appendingPathComponent(".hidden"))
        try Data(repeating: 2, count: 23).write(to: source.appendingPathComponent("nested/second"))
        let events = ProgressEvents()
        let result = await PorterSFTPBatch.runProgressProcess(
            arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: try PorterSFTPBatch.buildUploadScript(remoteDirectory: target.path, localAbsolutePath: source.path, isDirectory: true),
            cancellation: nil, currentFile: "tree", expectedBytes: 40, onProgress: { events.append($0) })
        #expect(result.exitCode == 0, "\(result.output)")
        #expect(events.values.last?.transferredBytes == 40)
    }

    @Test func cancellationStopsLocalTransferAndRetainsConfirmedBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("large")
        let target = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1_048_576).write(to: source)
        let cancellation = PorterSubprocessCancellation()
        let result = await PorterSFTPBatch.runProgressProcess(
            arguments: ["-vvv", "-B", "32768", "-R", "1", "-l", "1024", "-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: try PorterSFTPBatch.buildUploadScript(remoteDirectory: target.path, localAbsolutePath: source.path, isDirectory: false),
            cancellation: cancellation, currentFile: "large", expectedBytes: 1_048_576,
            onProgress: { if $0.transferredBytes >= 32768 { cancellation.cancel() } })
        #expect(result.wasCancelled)
    }
}

private final class ProgressEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SFTPTransferProgress] = []
    var values: [SFTPTransferProgress] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ event: SFTPTransferProgress) { lock.lock(); storage.append(event); lock.unlock() }
}
