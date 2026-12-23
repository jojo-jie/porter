import Foundation

/// Rate is computed from completed payload bytes, never from the selected size.
struct TransferMetrics: Codable, Equatable, Sendable {
    let engineLabel: String
    let fallbackReason: String?
    let duration: TimeInterval
    let bytes: Int64?

    var durationText: String {
        guard duration.isFinite, duration >= 0 else { return "—" }
        if duration < 0.1 { return "< 0.1 秒" }
        if duration < 60 { return String(format: "%.1f 秒", duration) }
        let seconds = Int(min(duration.rounded(), 999_999_999))
        return "\(seconds / 60) 分 \(seconds % 60) 秒"
    }

    var speedText: String? {
        guard let bytes, bytes > 0, duration.isFinite, duration > 0 else { return nil }
        let rate = Double(bytes) / duration
        guard rate.isFinite, rate >= 1, rate < Double(Int64.max) else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/s"
    }
}

struct UploadSummary: Sendable, Equatable {
    let succeeded: Int
    let skipped: Int
    let failed: Int
    let unfinished: Int
    let cancelled: Bool
    let warnings: [String]
    let metrics: TransferMetrics?

    var title: String {
        if cancelled { return "上传已取消" }
        if failed > 0 { return succeeded > 0 ? "部分上传失败" : "上传失败" }
        if !warnings.isEmpty { return "上传完成，暂存清理待确认" }
        if succeeded == 0 && skipped > 0 { return "已跳过全部项目" }
        return "上传完成"
    }

    var message: String { title + " · " + counts }

    var counts: String {
        var parts = ["成功 \(succeeded) 项"]
        if skipped > 0 { parts.append("跳过 \(skipped) 项") }
        if failed > 0 { parts.append("失败 \(failed) 项") }
        if unfinished > 0 { parts.append("未完成 \(unfinished) 项") }
        return parts.joined(separator: " · ")
    }
}
