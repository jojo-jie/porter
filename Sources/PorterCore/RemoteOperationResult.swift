import Foundation

public struct RemoteOperationResult: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case success
        case failure(exitCode: Int32?)
        case cancelled
    }

    public let status: Status
    public let message: String
    public let detail: String?

    public var succeeded: Bool {
        if case .success = status { return true }
        return false
    }

    public var wasCancelled: Bool {
        if case .cancelled = status { return true }
        return false
    }

    public init(status: Status, message: String, detail: String? = nil) {
        self.status = status
        self.message = message
        self.detail = detail
    }

    public static func subprocessFailure(prefix: String, exitCode: Int32, output: String, maxOutputLines: Int = 4) -> RemoteOperationResult {
        let detail = outputSnippet(output, maxOutputLines: maxOutputLines)
        if detail.isEmpty {
            return RemoteOperationResult(
                status: .failure(exitCode: exitCode),
                message: "\(prefix)（退出码 \(exitCode)）。"
            )
        }
        return RemoteOperationResult(
            status: .failure(exitCode: exitCode),
            message: "\(prefix)（退出码 \(exitCode)）：\n\(detail)",
            detail: detail
        )
    }

    private static func outputSnippet(_ output: String, maxOutputLines: Int) -> String {
        output
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(maxOutputLines)
            .joined(separator: "\n")
    }
}
