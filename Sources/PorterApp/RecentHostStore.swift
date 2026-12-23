import Foundation

struct RecentHostRecord: Codable, Equatable {
    let hostAlias: String
    let visitedAt: Date
}

@MainActor
final class RecentHostStore: ObservableObject {
    @Published private var recordsByHost: [String: RecentHostRecord] {
        didSet { save() }
    }

    private let defaultsKey = "porter.recentHosts"
    private let limit = 20

    init() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: RecentHostRecord].self, from: data)
        else {
            recordsByHost = [:]
            return
        }
        recordsByHost = decoded
    }

    func markVisited(_ hostAlias: String) {
        let trimmed = hostAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordsByHost[trimmed] = RecentHostRecord(hostAlias: trimmed, visitedAt: Date())
        pruneIfNeeded()
    }

    func recentAliases() -> [String] {
        recordsByHost.values
            .sorted { $0.visitedAt > $1.visitedAt }
            .map(\.hostAlias)
    }

    private func pruneIfNeeded() {
        let sorted = recordsByHost.values.sorted { $0.visitedAt > $1.visitedAt }
        guard sorted.count > limit else { return }
        recordsByHost = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.hostAlias, $0) })
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(recordsByHost) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
