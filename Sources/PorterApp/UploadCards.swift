import SwiftUI

private struct EngineBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(.caption, design: .monospaced).weight(.medium))
            .foregroundStyle(Color.porterAccent)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.porterAccent.opacity(0.09), in: Capsule())
            .fixedSize()
    }
}

struct UploadProgressCard: View {
    let progress: UploadProgressSnapshot
    let cancelling: Bool
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(cancelling ? "正在取消，等待确认…" : progress.statusText, systemImage: "arrow.up.doc")
                    .font(.headline)
                Spacer()
                if let engine = progress.engineLabel { EngineBadge(label: engine) }
            }
            if let reason = progress.fallbackReason {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            if let value = progress.fraction {
                HStack(spacing: 12) {
                    ProgressView(value: value).tint(Color.porterAccent)
                    Text("\(Int(value * 100))%").monospacedDigit()
                }
            } else {
                ProgressView().progressViewStyle(.linear).tint(Color.porterAccent)
            }
            if let bytes = progress.byteStatus {
                Text(bytes).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            }
            HStack {
                if let file = progress.currentFile {
                    Text(file).font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).help(file)
                }
                Spacer()
                Button(cancelling ? "正在取消…" : "取消上传", action: cancel)
                    .buttonStyle(.bordered).disabled(cancelling).porterPointingHandCursor(!cancelling)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .leading)
        .background(Color.porterSurface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.porterBorder))
    }
}

struct UploadResultCard: View {
    let summary: UploadSummary
    let destination: UploadDestination
    let details: String
    let errors: String?
    let retryCount: Int
    let retry: () -> Void
    @State private var expanded = false

    private var symbol: String {
        if summary.cancelled { return "stop.circle" }
        if summary.failed > 0 || !summary.warnings.isEmpty { return "exclamationmark.circle" }
        return "checkmark.circle"
    }

    private var tint: Color {
        if summary.failed > 0 { return .red }
        if !summary.warnings.isEmpty { return .orange }
        return summary.cancelled ? .secondary : .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(summary.title).font(.headline)
                Spacer()
                if let metrics = summary.metrics { EngineBadge(label: metrics.engineLabel) }
            }
            Text(summary.counts).monospacedDigit()
            if let metrics = summary.metrics {
                Text("耗时 " + metrics.durationText + (metrics.speedText.map { " · 平均 " + $0 } ?? ""))
                    .font(.callout).foregroundStyle(.secondary)
                if let reason = metrics.fallbackReason {
                    Text("使用 OpenSSH 的原因：" + reason).font(.callout).foregroundStyle(.secondary)
                }
            }
            if !summary.warnings.isEmpty {
                Text("有 \(summary.warnings.count) 项暂存清理未确认，请查看详情。")
                    .font(.callout).foregroundStyle(.orange)
            }
            Text("\(destination.host.name) → \(destination.remotePath)")
                .font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary).help(destination.remotePath)
            HStack {
                Button(expanded ? "收起详情" : "查看详情") { expanded.toggle() }
                    .buttonStyle(.bordered).porterPointingHandCursor()
                Spacer()
                if retryCount > 0 {
                    Button(summary.cancelled ? "重试未完成的 \(retryCount) 项" : "重试失败的 \(retryCount) 项", action: retry)
                        .buttonStyle(.bordered).porterPointingHandCursor()
                        .help("重试到 \(destination.host.name) → \(destination.remotePath)")
                }
            }
            if expanded {
                Divider()
                ScrollView {
                    Text([errors, details].compactMap { $0 }.joined(separator: "\n"))
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 144)
            }
        }
        .padding(18)
        .background(Color.porterSurface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.porterBorder))
    }
}
