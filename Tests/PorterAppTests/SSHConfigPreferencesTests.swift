import Foundation
import Testing
@testable import PorterApp

@MainActor
struct SSHConfigPreferencesTests {
    @Test func normalizedPathIsPersistedWithoutRecursiveObserver() throws {
        let suite = "porter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SSHConfigPreferencesStore(defaults: defaults)
        store.configPath = "  /tmp/example-config  "
        #expect(store.configPath == "/tmp/example-config")
        #expect(defaults.string(forKey: "porter.sshConfigPath") == "/tmp/example-config")
        store.configPath = "  "
        #expect(store.configPath == "~/.ssh/config")
        #expect(defaults.string(forKey: "porter.sshConfigPath") == "~/.ssh/config")
    }
}
