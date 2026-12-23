import AppKit
import Foundation

enum ExternalTerminalLauncher {
    enum Outcome {
        case success(statusMessage: String?)
        case failed(String)
    }

    @MainActor
    static func openSSHSession(app: ExternalTerminalApp, command: String, hostLabel: String) async -> Outcome {
        switch app {
        case .appleTerminal:
            return openAppleTerminal(command: command)
        case .warp:
            switch await WarpLaunchConfiguration.openSSHSession(command: command, hostLabel: hostLabel) {
            case .success(let statusMessage):
                return .success(statusMessage: statusMessage)
            case .failed(let message):
                return .failed(message)
            }
        case .iterm2:
            switch ITermLaunchConfiguration.openSSHSession(command: command) {
            case .success:
                return .success(statusMessage: nil)
            case .failed(let message):
                return .failed(message)
            }
        }
    }

    @MainActor
    static func showFailureAlert(_ detail: String) {
        let alert = NSAlert()
        alert.messageText = "无法打开终端"
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private static func openAppleTerminal(command: String) -> Outcome {
        let script = """
        tell application "Terminal"
            activate
            do script \(AppleScriptString.quoted(command))
        end tell
        """
        var errorInfo: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&errorInfo)

        if let errorInfo {
            let fallback = "请检查“系统设置 > 隐私与安全性 > 自动化”中 Porter 控制“终端”的权限。"
            let message = errorInfo[NSAppleScript.errorMessage] as? String ?? fallback
            return .failed(message)
        }
        return .success(statusMessage: nil)
    }
}

enum AppleScriptString {
    static func quoted(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
    }
}
