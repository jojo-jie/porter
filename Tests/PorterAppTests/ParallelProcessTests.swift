import Foundation
import Testing
@testable import PorterCore

struct ParallelProcessTests {
    @Test func cancellationStopsBothActiveChildrenAndPreventsNewOnes() throws {
        let token = PorterSubprocessCancellation()
        func sleeper() -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["5"]
            return process
        }
        let children = [sleeper(), sleeper()]
        defer {
            for child in children where child.isRunning { child.terminate() }
        }
        for child in children { try #require(try token.start(child)) }
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try #require(try token.start(finished))
        finished.waitUntilExit()
        token.cancel()
        #expect(!token.wasInterrupted(finished))
        token.detach(finished)
        #expect(try !token.start(sleeper()))
        for child in children {
            child.waitUntilExit()
            #expect(token.wasInterrupted(child))
            token.detach(child)
            #expect(child.terminationReason == .uncaughtSignal)
        }
    }

    @Test func neverReplayAmbiguousFailures() {
        for message in ["Connection closed", "Broken pipe", "Permission denied", "Failure", "put failed"] {
            #expect(!PorterSFTPBatch.channelRefused(exitCode: 255, output: message))
        }
        let refusal = "mux_client_request_session: session request failed: Session open refused by peer"
        #expect(PorterSFTPBatch.channelRefused(exitCode: 255, output: refusal))
        #expect(!PorterSFTPBatch.channelRefused(exitCode: 0, output: refusal))
        let reconnected = refusal + "\nAuthenticated to fixture using publickey.\n"
        #expect(!PorterSFTPBatch.channelRefused(exitCode: 1, output: reconnected + "Broken pipe"))
        #expect(PorterSFTPBatch.channelRefused(exitCode: 255,
            output: reconnected + "channel 0: open failed: administratively prohibited: refused"))
    }
}
