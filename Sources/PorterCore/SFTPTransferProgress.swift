import Foundation

/// Byte counts come from OpenSSH write acknowledgements / received data, never elapsed-time interpolation.
public struct SFTPTransferProgress: Sendable, Equatable {
    public let currentFile: String?
    public let transferredBytes: Int64
    public let totalBytes: Int64?
    public let bytesPerSecond: Double?
    public let estimatedTimeRemaining: TimeInterval?
    public var hasByteProgress: Bool

    public init(currentFile: String?, transferredBytes: Int64, totalBytes: Int64?,
                bytesPerSecond: Double?, estimatedTimeRemaining: TimeInterval?, hasByteProgress: Bool = true) {
        self.currentFile = currentFile
        self.transferredBytes = transferredBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.estimatedTimeRemaining = estimatedTimeRemaining
        self.hasByteProgress = hasByteProgress
    }
}

/// Parses the protocol diagnostics emitted by the system OpenSSH SFTP client with `-vvv`.
/// Unsupported client output leaves byte progress unavailable; it never manufactures a percentage.
public struct SFTPProgressParser: Sendable {
    public private(set) var transferredBytes: Int64 = 0
    public private(set) var currentFile: String?
    public private(set) var observedByteProgress = false
    private var lastWriteStatus: UInt32?

    public init(currentFile: String? = nil) { self.currentFile = currentFile }

    @discardableResult
    public mutating func consume(_ line: String) -> Bool {
        let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
        let statusPrefix = "debug3: SSH2_FXP_STATUS "
        if line.hasPrefix(statusPrefix) {
            lastWriteStatus = UInt32(line.dropFirst(statusPrefix.count))
            return false
        }
        if line.hasPrefix("debug2: sftp_upload: upload local ") || line.hasPrefix("debug2: do_upload: upload local ") {
            updateFile(from: line, start: "upload local \"", end: "\" to remote \"")
            return true
        }
        if line.hasPrefix("debug2: sftp_download: download remote ") || line.hasPrefix("debug2: do_download: download remote ") {
            updateFile(from: line, start: "download remote \"", end: "\" to local \"")
            return true
        }
        let prefix = "debug3: In write loop, ack for "
        if line.hasPrefix(prefix) {
            let status = lastWriteStatus
            lastWriteStatus = nil
            guard status == 0 else { return false }
            let fields = line.dropFirst(prefix.count).split(separator: " ")
            guard fields.count == 5, fields[2] == "bytes", fields[3] == "at",
                  UInt64(fields[0]) != nil, let count = Int64(fields[1]), count >= 0,
                  let offset = Int64(fields[4]), offset >= 0 else { return false }
            return add(count)
        }
        let received = "debug3: Received data "
        if line.hasPrefix(received) {
            let fields = line.dropFirst(received.count).split(separator: " ")
            guard fields.count == 3, fields[1] == "->",
                  let start = Int64(fields[0]), let end = Int64(fields[2]),
                  start >= 0, end >= start, end < Int64.max else { return false }
            return add(end - start + 1)
        }
        return false
    }

    private mutating func updateFile(from line: String, start: String, end: String) {
        guard let startRange = line.range(of: start),
              let endRange = line.range(of: end, options: .backwards), startRange.upperBound <= endRange.lowerBound else { return }
        currentFile = URL(fileURLWithPath: String(line[startRange.upperBound..<endRange.lowerBound])).lastPathComponent
    }

    private mutating func add(_ count: Int64) -> Bool {
        let sum = transferredBytes.addingReportingOverflow(count)
        guard !sum.overflow else { return false }
        transferredBytes = sum.partialValue
        observedByteProgress = true
        return true
    }
}

/// One stderr reader updates this object; finish is called only after both subprocess readers have joined.
final class SFTPProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var parser: SFTPProgressParser
    private let expectedBytes: Int64?
    private let callback: @Sendable (SFTPTransferProgress) -> Void
    private let started = ProcessInfo.processInfo.systemUptime
    private var lastEmitted: TimeInterval = 0

    init(currentFile: String?, expectedBytes: Int64?, callback: @escaping @Sendable (SFTPTransferProgress) -> Void) {
        parser = SFTPProgressParser(currentFile: currentFile)
        self.expectedBytes = expectedBytes.flatMap { $0 >= 0 ? $0 : nil }
        self.callback = callback
    }

    /// Return false for verbose diagnostics so protocol chatter and SSH details never accumulate in the result.
    func consume(_ line: String) -> Bool {
        lock.lock()
        let changed = parser.consume(line)
        let now = ProcessInfo.processInfo.systemUptime
        let snapshot = changed && now - lastEmitted >= 0.1 ? makeSnapshot(now: now) : nil
        if snapshot != nil { lastEmitted = now }
        lock.unlock()
        if let snapshot { callback(snapshot) }
        return !line.hasPrefix("debug1:") && !line.hasPrefix("debug2:") && !line.hasPrefix("debug3:")
    }

    func finish() {
        lock.lock()
        let snapshot = makeSnapshot(now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()
        callback(snapshot)
    }

    private func makeSnapshot(now: TimeInterval) -> SFTPTransferProgress {
        let elapsed = now - started
        let speed = parser.observedByteProgress && elapsed >= 0.25 && parser.transferredBytes > 0
            ? Double(parser.transferredBytes) / elapsed : nil
        // A source can grow after the size snapshot. Do not show a false 100% or negative ETA.
        let observed = parser.observedByteProgress || expectedBytes == 0
        let total = observed ? expectedBytes.flatMap { $0 >= parser.transferredBytes ? $0 : nil } : nil
        let eta = total.flatMap { total in speed.map { Double(total - parser.transferredBytes) / $0 } }
        return SFTPTransferProgress(currentFile: parser.currentFile, transferredBytes: parser.transferredBytes,
            totalBytes: total, bytesPerSecond: speed, estimatedTimeRemaining: eta, hasByteProgress: observed)
    }
}
