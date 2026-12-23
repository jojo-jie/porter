import Foundation
import PorterCore

/// One helper per wave. Only a refusal before transfer may switch engines.
enum RustTransfer {
    struct Item: Sendable {
        let local: String
        let remote: String
        let size: Int64
    }

    static var executable: URL? {
        let bundle = Bundle.main
        let url: URL
        if bundle.bundleURL.pathExtension.lowercased() == "app" {
            url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/porter-transfer")
        } else if let binary = bundle.executableURL {
            url = binary.deletingLastPathComponent().appendingPathComponent("porter-transfer")
        } else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static var unavailableReason: String? {
        TransferEnginePreferences.current.engine == .rust && executable == nil ? "未找到 Rust 辅助程序" : nil
    }

    struct Configuration: Sendable {
        let helper: URL
        let concurrency: Int

        var automatic = false

        static func forUpload(preferences: TransferEnginePreferences = .current,
                              helper: URL? = RustTransfer.executable) -> Self? {
            guard preferences.engine == .rust, let helper else { return nil }
            return Self(helper: helper, concurrency: preferences.concurrency)
        }

        static func forDownload(preferences: TransferEnginePreferences = .current,
                                helper: URL? = RustTransfer.executable) -> Self? {
            guard preferences.engine != .openSSH, let helper else { return nil }
            return Self(helper: helper, concurrency: preferences.concurrency, automatic: preferences.engine == .automatic)
        }

        func shouldDownload(count: Int, size: UInt64?) -> Bool {
            guard count > 0, let size, size <= UInt64(Int64.max) else { return false }
            return !automatic || (count >= 2 && size <= TransferEnginePreferences.smallFileLimit)
        }
    }

    static func run(items: [Item], upload: Bool, concurrency: Int, host: String, configPath: String?,
                    session: PorterSSHTransferSession?, cancellation: PorterSubprocessCancellation?,
                    onLaunch: (@MainActor @Sendable () -> Void)? = nil,
                    onFallback: (@Sendable (String) -> Void)? = nil,
                    onProgress: @escaping @Sendable (SFTPTransferProgress) -> Void,
                    helperURL: URL? = nil) async -> [RemoteOperationResult]? {
        guard let helper = helperURL ?? executable, (1...32).contains(concurrency),
              let input = manifest(items) else {
            onFallback?("当前路径或批次不适用 Rust")
            return nil
        }
        let args = [upload ? "upload" : "download", String(concurrency)]
            + PorterSSHTransferSession.subsystemArguments(host: host, configPath: configPath, session: session)
        let progress = Reporter(items: items)
        let result = await PorterSubprocess.runAsync(executable: helper.path, arguments: args,
            stdin: input, cancellation: cancellation, outputLimit: 2_097_152, onLaunch: onLaunch, onStandardErrorLine: { line in
                if let update = progress.consume(line) { onProgress(update) }
                // SSH diagnostics must never be interpreted as helper acknowledgements.
                return false
            })
        let results = outcomes(count: items.count, upload: upload, exitCode: result.exitCode, output: result.output,
                        cancelled: result.wasCancelled || Task.isCancelled, diagnostic: progress.diagnostic)
        if results == nil { onFallback?("服务器未声明支持硬链接") }
        return results
    }

    static func manifest(_ items: [Item]) -> String? {
        guard (1...128).contains(items.count) else { return nil }
        var input = ""
        var total: Int64 = 0
        for item in items {
            guard item.size >= 0, item.size <= Int64.max - total, item.local.hasPrefix("/"),
                  !item.remote.hasPrefix("~") || item.remote.hasPrefix("~/"),
                  ![item.local, item.remote].contains(where: { path in
                      path.utf8.count > 16_384 || path.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 }
                  }) else { return nil }
            total += item.size
            // ~//foo must never become absolute /foo.
            let remote = item.remote.hasPrefix("~/")
                ? String(item.remote.dropFirst(2).drop(while: { $0 == "/" })) : item.remote
            guard !remote.isEmpty else { return nil }
            input += "\(item.size)\t\(hex(item.local))\t\(hex(remote))\n"
        }
        return input
    }

    static func outcomes(count: Int, upload: Bool, exitCode: Int32, output: String, cancelled: Bool,
                         diagnostic: String? = nil) -> [RemoteOperationResult]? {
        if !cancelled && exitCode == 78 && output == "FALLBACK\n" { return nil }
        let action = upload ? "上传" : "下载"
        let missing = cancelled
            ? RemoteOperationResult(status: .cancelled, message: "\(action)已取消。")
            : RemoteOperationResult(status: .failure(exitCode: exitCode), message: "Rust 未确认\(action)结果。", detail: diagnostic)
        var results = Array(repeating: missing, count: count)
        var seen = Set<Int>()
        var published = Set<Int>()
        // An incomplete last line can result from cancellation midway through a write.
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count >= 2, let i = Int(fields[1]), results.indices.contains(i),
                  fields[1] == String(i) else { continue }
            if fields[0] == "ACK", fields.count == 2, upload {
                published.insert(i)
                continue
            }
            if !seen.insert(i).inserted {
                results[i] = missing
                continue
            }
            if fields[0] == "OK", fields.count == 2 {
                results[i] = .init(status: .success, message: "\(action)完成（Rust SFTP）")
            } else if fields[0] == "CANCEL", fields.count == 2 {
                results[i] = .init(status: .cancelled, message: "\(action)已取消。")
            } else if fields.count == 3, let detail = unhex(fields[2]) {
                if fields[0] == "WARN" {
                    results[i] = .init(status: .success, message: "\(action)完成，暂存清理未确认。", detail: detail)
                } else if fields[0] == "ERR" {
                    results[i] = .init(status: .failure(exitCode: exitCode), message: "Rust \(action)失败。", detail: detail)
                }
            }
        }
        // LINK is irreversible. Missing cleanup confirmation must not put a
        // published file back in the retry queue, even after a later ERR.
        for i in published where !results[i].succeeded {
            results[i] = .init(status: .success, message: "上传完成，暂存清理未确认。",
                               detail: "远端已确认发布，暂存清理未确认。")
        }
        return results
    }

    private static func hex(_ path: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(path.utf8.count * 2)
        for byte in path.utf8 {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func unhex(_ value: Substring) -> String? {
        guard !value.isEmpty, value.utf8.count <= 16_384 else { return nil }
        var iterator = value.makeIterator()
        var bytes = [UInt8]()
        while let high = iterator.next() {
            guard let low = iterator.next(), high.isASCII, low.isASCII,
                  let a = high.hexDigitValue, let b = low.hexDigitValue else { return nil }
            bytes.append(UInt8(a * 16 + b))
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    // Only the serial stderr drain mutates the reporter. runAsync joins it before reading diagnostic.
    final class Reporter: @unchecked Sendable {
        private let items: [Item]
        private let total: Int64
        private let started = ProcessInfo.processInfo.systemUptime
        private var remaining: [Int64]
        private var bytes: Int64 = 0
        private(set) var diagnostic: String?

        init(items: [Item]) {
            self.items = items
            remaining = items.map(\.size)
            total = remaining.reduce(0, +)
        }

        func consume(_ line: String) -> SFTPTransferProgress? {
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[0] == "P", let index = Int(parts[1]),
                  items.indices.contains(index), let delta = Int64(parts[2]),
                  delta > 0, delta <= remaining[index] else {
                if !line.hasPrefix("P ") { diagnostic = String(line.prefix(2048)) }
                return nil
            }
            remaining[index] -= delta
            bytes += delta
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let speed = elapsed >= 0.25 ? Double(bytes) / elapsed : nil
            return SFTPTransferProgress(currentFile: (items[index].local as NSString).lastPathComponent,
                transferredBytes: bytes, totalBytes: total, bytesPerSecond: speed,
                estimatedTimeRemaining: speed.map { Double(total - bytes) / $0 })
        }
    }
}
