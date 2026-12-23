import PorterCore
import SwiftUI

struct ConnectionFailurePanel: View {
    let failure: AppModel.ConnectionFailure
    let isTesting: Bool
    let onRetry: () -> Void
    let onConfiguration: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(failure.issue.title, systemImage: "exclamationmark.triangle")
                .font(.headline)
                .foregroundStyle(.red)
            Text(failure.issue.guidance)
                .font(.callout)
                .foregroundStyle(.secondary)
            DisclosureGroup("原始错误 · \(failure.host)") {
                Text(failure.message)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            }
            HStack {
                Button("重新测试连接", action: onRetry).disabled(isTesting)
                Button("检查 SSH 配置", action: onConfiguration)
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.porterSurface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.porterBorder, lineWidth: 1))
    }
}
