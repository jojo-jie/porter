import Foundation
import PorterCore
import Testing
@testable import PorterApp

@MainActor
struct HostOrderStoreTests {
    private let hosts = ["a", "b", "c", "d"].map { SSHHost(name: $0) }

    @Test func restoresBothGroupsAndUnpinsToManualPosition() throws {
        let suite = "porter.hostOrder.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HostOrderStore(defaults: defaults)
        #expect(store.ordered(hosts) == hosts)
        store.move([3], to: 0, visible: hosts, all: hosts)
        store.togglePin("b")
        store.togglePin("c")
        #expect(store.ordered(hosts).map(\.id) == ["c", "b", "d", "a"])
        store.move([0], to: 2, visible: [hosts[2], hosts[1]], all: hosts)
        let restored = HostOrderStore(defaults: defaults)
        #expect(restored.ordered(hosts).map(\.id) == ["b", "c", "d", "a"])
        restored.togglePin("b")
        #expect(restored.ordered(hosts).map(\.id) == ["c", "d", "a", "b"])
    }

    @Test func filteredMoveKeepsHiddenSlotsAndHandlesRefresh() throws {
        let suite = "porter.hostOrder.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HostOrderStore(defaults: defaults)
        store.move([0], to: 2, visible: [hosts[0], hosts[2]], all: hosts)
        #expect(store.ordered(hosts).map(\.id) == ["c", "b", "a", "d"])
        let refreshed = [SSHHost(name: "e"), SSHHost(name: "a", port: "2222"), hosts[2]]
        #expect(store.ordered(refreshed) == [hosts[2], refreshed[1], refreshed[0]])
    }

    @Test func droppingOnRowMovesToItsPositionWithinSection() throws {
        let suite = "porter.hostOrder.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HostOrderStore(defaults: defaults)
        store.togglePin("a")
        let regular = Array(hosts.dropFirst())
        #expect(!store.move("a", onto: "b", visible: regular, all: hosts))
        #expect(store.move("b", onto: "d", visible: regular, all: hosts))
        #expect(store.ordered(hosts).map(\.id) == ["a", "c", "d", "b"])
        let reordered = Array(store.ordered(hosts).dropFirst())
        #expect(store.move("b", onto: "c", visible: reordered, all: hosts))
        #expect(store.ordered(hosts) == hosts)
    }
}
