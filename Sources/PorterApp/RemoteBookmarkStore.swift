import Foundation

struct RemoteBookmark: Codable, Equatable, Identifiable, Sendable {
    let path: String
    var name: String? = nil

    var id: String { path }
    var displayName: String {
        if let name, !name.isEmpty { return name }
        if path == "/" { return "根目录" }
        if path == "~" || path == "~/" { return "主目录" }
        return path.split(separator: "/").last.map(String.init) ?? path
    }
}

@MainActor
final class RemoteBookmarkStore: ObservableObject {
    static let legacyDefaultsKey = "porter.remoteDirectoryBookmarks"
    static let defaultsKey = "porter.remoteDirectoryBookmarks.v2"

    @Published private var bookmarksByHost: [String: [RemoteBookmark]] {
        didSet { save() }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: [RemoteBookmark]].self, from: data) {
            bookmarksByHost = decoded
        } else if let data = defaults.data(forKey: Self.legacyDefaultsKey),
                  let legacy = try? JSONDecoder().decode([String: [String]].self, from: data) {
            bookmarksByHost = legacy.mapValues { paths in
                var seen = Set<String>()
                return paths.filter { seen.insert($0).inserted }.map { RemoteBookmark(path: $0) }
            }
            // Keep the original bytes under the old key as a lossless migration backup.
            if defaults.data(forKey: Self.defaultsKey) == nil { save() }
        } else {
            bookmarksByHost = [:]
        }
    }

    func entries(for host: String) -> [RemoteBookmark] {
        bookmarksByHost[host, default: []]
    }

    func bookmarks(for host: String) -> [String] {
        entries(for: host).map(\.path)
    }

    func contains(_ path: String, for host: String) -> Bool {
        entries(for: host).contains { $0.path == path }
    }

    func add(_ path: String, for host: String, name: String? = nil) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        restore(RemoteBookmark(path: trimmed, name: normalizedName(name)), for: host)
    }

    func rename(_ path: String, name: String, for host: String) {
        guard let index = bookmarksByHost[host]?.firstIndex(where: { $0.path == path }) else { return }
        let normalized = normalizedName(name)
        guard bookmarksByHost[host]?[index].name != normalized else { return }
        bookmarksByHost[host]?[index].name = normalized
    }

    /// Restore the whole record, including its custom name. Never overwrite a re-added bookmark.
    func restore(_ bookmark: RemoteBookmark, for host: String) {
        guard !contains(bookmark.path, for: host) else { return }
        var entries = entries(for: host)
        entries.append(bookmark)
        entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        bookmarksByHost[host] = entries
    }

    @discardableResult
    func remove(_ path: String, for host: String) -> RemoteBookmark? {
        guard let removed = entries(for: host).first(where: { $0.path == path }) else { return nil }
        let remaining = entries(for: host).filter { $0.path != path }
        if remaining.isEmpty { bookmarksByHost.removeValue(forKey: host) }
        else { bookmarksByHost[host] = remaining }
        return removed
    }

    private func normalizedName(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(bookmarksByHost) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
