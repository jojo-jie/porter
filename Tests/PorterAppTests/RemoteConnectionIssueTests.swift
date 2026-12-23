import Testing
import PorterCore

struct RemoteConnectionIssueTests {
    @Test func diagnosticsDistinguishAuthenticationFromFilePermissions() {
        #expect(RemoteConnectionIssue.classify("Permission denied (publickey,password).").kind == .authentication)
        #expect(RemoteConnectionIssue.classify("dest open: Permission denied").kind == .permission)
        #expect(RemoteConnectionIssue.classify("REMOTE HOST IDENTIFICATION HAS CHANGED!").kind == .hostKey)
    }

    @Test func networkAndSubsystemFailuresHaveSpecificGuidance() {
        #expect(RemoteConnectionIssue.classify("Could not resolve hostname example.invalid").kind == .resolution)
        #expect(RemoteConnectionIssue.classify("connect: Operation timed out").kind == .timeout)
        #expect(RemoteConnectionIssue.classify("Connection refused").kind == .refused)
        #expect(RemoteConnectionIssue.classify("subsystem request failed on channel 0").kind == .subsystem)
        #expect(RemoteConnectionIssue.classify("Unexpected EOF").kind == .unknown)
    }
}
