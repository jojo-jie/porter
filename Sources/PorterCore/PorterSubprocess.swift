import Darwin
import Foundation

/// Cooperative cancellation for `Process`-backed OpenSSH invocations.
public final class PorterSubprocessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]
    private var interrupted = Set<ObjectIdentifier>()
    private var cancelled = false

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public init() {}

    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        for process in processes.values where process.isRunning {
            interrupted.insert(ObjectIdentifier(process))
            process.terminate()
        }
    }

    /// Starting and cancellation share a lock: cancellation either prevents launch or
    /// sees a running process. Never call `terminate()` on an unlaunched Process.
    func start(_ process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        processes[ObjectIdentifier(process)] = process
        return true
    }

    func detach(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        processes.removeValue(forKey: ObjectIdentifier(process))
        interrupted.remove(ObjectIdentifier(process))
    }

    func wasInterrupted(_ process: Process) -> Bool {
        lock.withLock { interrupted.contains(ObjectIdentifier(process)) }
    }
}

private final class PorterPipeReadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

public enum PorterSubprocess {
    public struct Result: Sendable {
        public let exitCode: Int32
        public let output: String
        public let wasCancelled: Bool
    }

    public static func run(
        executable: String,
        arguments: [String],
        stdin: String? = nil,
        cancellation: PorterSubprocessCancellation? = nil,
        outputLimit: Int? = nil,
        onLaunch: () -> Void = {},
        onStandardErrorLine: (@Sendable (String) -> Bool)? = nil
    ) -> Result {
        if cancellation?.isCancelled == true {
            return Result(exitCode: 130, output: "已取消。", wasCancelled: true)
        }

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = stdin != nil ? Pipe() : nil

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        if let stdinPipe {
            // A cancelled/failed SFTP child can close stdin mid-write. Suppress
            // SIGPIPE on this descriptor only; keep process-wide signal policy intact.
            guard fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                return Result(exitCode: 127, output: String(cString: strerror(errno)), wasCancelled: cancellation?.isCancelled == true)
            }
            process.standardInput = stdinPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        defer { cancellation?.detach(process) }

        do {
            if let cancellation {
                guard try cancellation.start(process) else {
                    return Result(exitCode: 130, output: "已取消。", wasCancelled: true)
                }
            } else {
                try process.run()
            }
            onLaunch()
            let stdoutRead = readPipeAsync(stdoutPipe, outputLimit: outputLimit)
            let stderrRead = readPipeAsync(stderrPipe, outputLimit: outputLimit, onLine: onStandardErrorLine)
            var inputWriteFailure: String?
            if let stdin, let stdinPipe {
                // A child may exit before consuming its input. Keep draining both
                // output pipes even when writing fails, and always close stdin.
                do {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
                } catch {
                    inputWriteFailure = error.localizedDescription
                    if process.isRunning { process.terminate() }
                }
                try? stdinPipe.fileHandleForWriting.close()
            }
            process.waitUntilExit()
            let out = String(decoding: stdoutRead(), as: UTF8.self)
            let err = String(decoding: stderrRead(), as: UTF8.self)
            let merged = [out, err, inputWriteFailure ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            // A sibling may be cancelled while this child drains its last bytes.
            // Preserve cancellation of non-transfer commands and SSH probes.
            let wasCancelled = executable == "/usr/bin/sftp"
                ? cancellation?.wasInterrupted(process) == true
                : cancellation?.isCancelled == true
            // Do not report success if the child accepted only part of a batch script.
            let exitCode = process.terminationStatus == 0 && inputWriteFailure != nil ? 74 : process.terminationStatus
            return Result(exitCode: exitCode, output: merged, wasCancelled: wasCancelled)
        } catch {
            return Result(exitCode: 127, output: error.localizedDescription, wasCancelled: cancellation?.isCancelled == true)
        }
    }

    // A cooperative Swift worker must not wait for pipe drains queued behind
    // other blocking tasks. Process waits belong on a dispatch worker.
    static func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: work())
            }
        }
    }

    /// Runs blocking Process work off the caller's actor and bridges structured
    /// task cancellation to the underlying child process.
    public static func runAsync(
        executable: String,
        arguments: [String],
        stdin: String? = nil,
        cancellation: PorterSubprocessCancellation? = nil,
        outputLimit: Int? = nil,
        onLaunch: (@MainActor @Sendable () -> Void)? = nil,
        onStandardErrorLine: (@Sendable (String) -> Bool)? = nil
    ) async -> Result {
        let cancellation = cancellation ?? PorterSubprocessCancellation()
        return await withTaskCancellationHandler {
            // Queue the UI notification after Process.run succeeds. Join it before returning
            // so even a short-lived child cannot update the next wave's history.
            let (result, notification) = await PorterSubprocess.blocking {
                var notification: Task<Void, Never>?
                let result = run(executable: executable, arguments: arguments, stdin: stdin, cancellation: cancellation,
                    outputLimit: outputLimit, onLaunch: {
                        if let onLaunch { notification = Task { @MainActor in onLaunch() } }
                    }, onStandardErrorLine: onStandardErrorLine)
                return (result, notification)
            }
            await notification?.value
            return result
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func readPipeAsync(
        _ pipe: Pipe,
        outputLimit: Int?,
        onLine: (@Sendable (String) -> Bool)? = nil
    ) -> @Sendable () -> Data {
        let group = DispatchGroup()
        let box = PorterPipeReadBox()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { group.leave() }
            var captured = Data()
            var pending = Data()
            func append(_ data: Data) {
                captured.append(data)
                if let limit = outputLimit, captured.count > max(0, limit) {
                    captured.removeFirst(captured.count - max(0, limit))
                }
            }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                // Foundation read(upToCount:) may fill the requested buffer before returning.
                // POSIX read returns available pipe bytes immediately, which is essential for live progress.
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(pipe.fileHandleForReading.fileDescriptor, bytes.baseAddress, bytes.count)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                let chunk = Data(buffer.prefix(count))
                guard let onLine else {
                    append(chunk)
                    continue
                }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let lineData = Data(pending[...newline])
                    pending.removeSubrange(...newline)
                    let line = String(decoding: lineData.dropLast(), as: UTF8.self)
                    if onLine(line) { append(lineData) }
                }
                // A hostile unterminated diagnostic must not grow the parsing buffer indefinitely.
                if pending.count > 65_536 {
                    if onLine(String(decoding: pending, as: UTF8.self)) { append(pending) }
                    pending.removeAll(keepingCapacity: true)
                }
            }
            if !pending.isEmpty, onLine?(String(decoding: pending, as: UTF8.self)) != false {
                append(pending)
            }
            box.set(captured)
        }
        return {
            group.wait()
            return box.get()
        }
    }
}
