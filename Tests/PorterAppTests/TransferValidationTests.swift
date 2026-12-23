import Foundation
import PorterCore
import Testing
@testable import PorterApp

struct TransferValidationTests {
    @Test func concurrentSubprocessesDrainBothPipes() async {
        await withTaskGroup(of: PorterSubprocess.Result.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await PorterSubprocess.runAsync(executable: "/bin/sh",
                        arguments: ["-c", "cat; echo done >&2"],
                        stdin: String(repeating: "x", count: 131_072), outputLimit: 16)
                }
            }
            for await result in group {
                #expect(result.exitCode == 0)
                #expect(result.output == String(repeating: "x", count: 16) + "\ndone\n")
            }
        }
    }

    @Test func downloadRejectsBatchCommandSeparatorBeforeConnecting() async {
        let result = await RemoteDownloader.download(
            host: "unused-test-host",
            remotePath: "/tmp/item\n!touch /tmp/should-never-run",
            destinationDirectory: FileManager.default.temporaryDirectory,
            remoteIsDirectory: false
        )
        #expect(!result.succeeded)
        #expect(!result.wasCancelled)
    }
}
