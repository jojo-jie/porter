import Testing
@testable import PorterApp

@MainActor
struct RemoteEditConnectionIdentityTests {
    @Test func sameAliasInDifferentConfigsUsesDifferentSessionAndCache() {
        let coordinator = RemoteFileEditCoordinator()
        let firstConfig = "/tmp/porter-example-a.conf"
        let secondConfig = "/tmp/porter-example-b.conf"
        #expect(coordinator.sessionKey(host: "example", remotePath: "/files/report.txt", configPath: firstConfig)
            != coordinator.sessionKey(host: "example", remotePath: "/files/report.txt", configPath: secondConfig))
        #expect(RemoteFileEditCoordinator.cacheHostIdentity(host: "example", configPath: firstConfig)
            != RemoteFileEditCoordinator.cacheHostIdentity(host: "example", configPath: secondConfig))
    }

    @Test func equivalentDefaultConfigSpellingsShareIdentity() {
        let implicitDefault = RemoteFileEditCoordinator.cacheHostIdentity(host: "example", configPath: nil)
        #expect(implicitDefault == RemoteFileEditCoordinator.cacheHostIdentity(host: "example", configPath: "~/.ssh/config"))
        #expect(implicitDefault == RemoteFileEditCoordinator.cacheHostIdentity(host: "example", configPath: ""))
    }

    @Test func canonicalPathsShareSessionAndDifferentHostsRemainSeparate() {
        let coordinator = RemoteFileEditCoordinator()
        #expect(coordinator.sessionKey(host: "example", remotePath: "/files//report.txt", configPath: nil)
            == coordinator.sessionKey(host: "example", remotePath: "/files/report.txt", configPath: nil))
        #expect(RemoteFileEditCoordinator.cacheHostIdentity(host: "example-a", configPath: nil)
            != RemoteFileEditCoordinator.cacheHostIdentity(host: "example-b", configPath: nil))
    }
}
