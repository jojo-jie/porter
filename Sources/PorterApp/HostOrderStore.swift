import PorterCore
import SwiftUI

@MainActor
final class HostOrderStore: ObservableObject {
    private struct Order: Codable {
        var pinned: [String] = []
        var manual: [String] = []
    }

    private let defaults: UserDefaults
    private let key = "porter.hostOrder"
    @Published private var order: Order {
        didSet {
            if let data = try? JSONEncoder().encode(order) {
                defaults.set(data, forKey: key)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        order = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Order.self, from: $0) } ?? Order()
    }

    func isPinned(_ alias: String) -> Bool {
        order.pinned.contains(alias)
    }

    func togglePin(_ alias: String) {
        if isPinned(alias) {
            order.pinned.removeAll { $0 == alias }
        } else {
            order.pinned.insert(alias, at: 0)
        }
    }

    func ordered(_ hosts: [SSHHost]) -> [SSHHost] {
        var remaining = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = (order.pinned + order.manual).compactMap { remaining.removeValue(forKey: $0) }
        result += hosts.filter { remaining[$0.id] != nil }
        return result
    }

    func move(_ source: String, onto target: String, visible: [SSHHost], all: [SSHHost]) -> Bool {
        guard source != target,
              let from = visible.firstIndex(where: { $0.id == source }),
              let to = visible.firstIndex(where: { $0.id == target }) else { return false }
        // SwiftUI insertion offsets refer to the list before removal.
        return move([from], to: from < to ? to + 1 : to, visible: visible, all: all)
    }

    @discardableResult
    func move(_ offsets: IndexSet, to destination: Int, visible: [SSHHost], all: [SSHHost]) -> Bool {
        var aliases = visible.map(\.id)
        guard let first = aliases.first, !offsets.isEmpty,
              offsets.allSatisfy(aliases.indices.contains), (0...aliases.count).contains(destination) else { return false }
        let pinned = isPinned(first)
        let slots = Set(aliases)
        // Keep hidden rows and the original positions of pinned hosts for later unpinning.
        var sequence = pinned ? order.pinned : order.manual
        if !pinned {
            let known = Set(sequence)
            sequence += all.map(\.id).filter { !known.contains($0) }
        }
        guard sequence.filter(slots.contains) == aliases,
              aliases.allSatisfy({ isPinned($0) == pinned }) else { return false }
        aliases.move(fromOffsets: offsets, toOffset: destination)
        let indices = sequence.indices.filter { slots.contains(sequence[$0]) }
        for (index, alias) in zip(indices, aliases) {
            sequence[index] = alias
        }
        if pinned {
            order.pinned = sequence
        } else {
            order.manual = sequence
        }
        return true
    }
}
