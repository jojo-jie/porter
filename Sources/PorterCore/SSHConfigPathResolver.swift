import Foundation

public enum SSHConfigPathResolver {
    public static let defaultConfigPath = "~/.ssh/config"
    public static let preferenceKey = "porter.sshConfigPath"

    public static var preferredConfigPath: String? {
        UserDefaults.standard.string(forKey: preferenceKey)
    }

    /// Leave the default unset so OpenSSH still loads both user and system config.
    /// Custom paths are individual argv elements, never interpolated into shell code.
    public static func commandLineArguments(forConfigPath path: String?) -> [String] {
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let url = resolvedFileURL(forConfigPath: path).standardizedFileURL
        let defaultURL = resolvedFileURL(forConfigPath: defaultConfigPath).standardizedFileURL
        guard url != defaultURL else { return [] }
        return ["-F", url.path]
    }

    public static func expandTilde(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return expandTilde(defaultConfigPath) }
        if trimmed == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if trimmed.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(trimmed.dropFirst(2))).path
        }
        return trimmed
    }

    public static func resolvedFileURL(forConfigPath path: String) -> URL {
        URL(fileURLWithPath: expandTilde(path), isDirectory: false)
    }

    /// Rejects paths that could break parsing or mislead the file picker.
    public static func validationIssue(forConfigPath path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "路径不能为空。" }
        if trimmed.contains("\n") || trimmed.contains("\r") { return "路径不能包含换行。" }
        return nil
    }
}
