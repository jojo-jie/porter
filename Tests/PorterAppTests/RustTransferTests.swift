import Foundation
import Testing
@testable import PorterApp
import PorterCore

struct RustTransferTests {
    @Test func pathsAreLiteralUTF8AndHomePathsStayRelative() {
        let item = RustTransfer.Item(local: "/a \t'\"*$", remote: "~//中?", size: 7)
        #expect(RustTransfer.manifest([item]) == "7\t2f61200927222a24\te4b8ad3f\n")
        for path in ["~user/file", "~", "~/", "", "/a\n", "/b\r", "/c\0"] {
            #expect(RustTransfer.manifest([.init(local: "/a", remote: path, size: 1)]) == nil)
        }
        #expect(RustTransfer.manifest([.init(local: "/a", remote: "/b", size: 262145)]) != nil)
        let large = RustTransfer.Item(local: "/a", remote: "/b", size: Int64.max)
        #expect(RustTransfer.manifest([large, large]) == nil)
        #expect(RustTransfer.manifest(Array(repeating: item, count: 129)) == nil)
    }

    @Test func orderedResultsRetainOnlyCompleteAcknowledgementsOnCancel() throws {
        let outcomes = try #require(RustTransfer.outcomes(count: 4, upload: true, exitCode: 130,
            output: "OK 2\nWARN 0 6869\nERR 3 626164\nOK 1", cancelled: true))
        #expect(outcomes.map(\.succeeded) == [true, false, true, false])
        #expect(outcomes[0].detail == "hi")
        #expect(outcomes[1].wasCancelled)
        #expect(!outcomes[3].wasCancelled && outcomes[3].detail == "bad")
    }

    @Test func mixedResultsKeepFailuresSeparateFromCancellation() throws {
        for upload in [true, false] {
            let outcomes = try #require(RustTransfer.outcomes(count: 5, upload: upload, exitCode: 130,
                output: "ERR 2 64656e696564\nOK 1\nCANCEL 0\nERR 3 626164\nERR 4 6261", cancelled: true))
            #expect(outcomes.map(\.wasCancelled) == [true, false, false, false, true])
            #expect(outcomes.map(\.succeeded) == [false, true, false, false, false])
            #expect(outcomes[2].detail == "denied")
            #expect(outcomes[3].detail == "bad")
        }
    }

    @Test func onlyExplicitRefusalPermitsFallback() throws {
        for (status, output, cancelled) in [(78, "FALLBACK\n", true), (1, "FALLBACK\n", false),
                                             (78, "FALLBACK\nOK 0\n", false), (78, "", false)] {
            #expect(RustTransfer.outcomes(count: 1, upload: true, exitCode: Int32(status),
                                          output: output, cancelled: cancelled) != nil)
        }
        #expect(RustTransfer.outcomes(count: 1, upload: true, exitCode: 78,
                                      output: "FALLBACK\n", cancelled: false) == nil)
        let results = try #require(RustTransfer.outcomes(count: 4, upload: false, exitCode: 1,
            output: "OK 0\nOK 0\nERR 1 626164\nWARN 2 z\nOK -1\nOK 4\nOK 3\n", cancelled: false))
        #expect(results.map(\.succeeded) == [false, false, false, true])
        #expect(results[1].detail == "bad")
    }

    @Test func interleavedProgressIsBoundedPerItem() {
        let reporter = RustTransfer.Reporter(items: [
            .init(local: "/a", remote: "a", size: 8), .init(local: "/b", remote: "b", size: 3)
        ])
        #expect(reporter.consume("P 1 2")?.transferredBytes == 2)
        for line in ["P 1 2", "P 0 -1", "P 2 1", "P -1 2", "P 0 9223372036854775807", "OK 0"] {
            #expect(reporter.consume(line) == nil)
        }
        #expect(reporter.consume("P 0 8")?.transferredBytes == 10)
        let update = reporter.consume("P 1 1")
        #expect(update?.currentFile == "b")
        #expect(update?.transferredBytes == 11 && update?.totalBytes == 11)
    }
}

extension RustTransferTests {
    @Test func helperProtocolSeparatesDiagnosticsAndReturnsOrderedWarnings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("fixture")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = upload
        test "$2" = 8
        shift 2
        while [ "$#" -gt 4 ]; do shift; done
        test "$1" = -s
        test "$2" = --
        test "$3" = fixture
        test "$4" = sftp
        read -r size local remote
        test "$size:$local:$remote" = "3:2f61:61"
        read -r size local remote
        test "$size:$local:$remote" = "4:2f62:62"
        echo 'P 1 4' >&2
        echo 'OK 0' >&2
        echo 'WARN 1 6869'
        echo 'ERR 0 626164'
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let items: [RustTransfer.Item] = [
            .init(local: "/a", remote: "~/a", size: 3), .init(local: "/b", remote: "b", size: 4)
        ]
        let results = await RustTransfer.run(items: items, upload: true, concurrency: 8, host: "fixture",
            configPath: nil, session: nil, cancellation: nil, onProgress: { update in
                #expect(update.transferredBytes == 4)
            }, helperURL: helper)
        #expect(results?.map(\.succeeded) == [false, true])
        #expect(results?.map(\.detail) == ["bad", "hi"])
    }
}

extension RustTransferTests {
    @Test func uploadAcknowledgementSurvivesCancellationAndCleanupErrors() throws {
        let output = "ACK 0\nACK 2\nOK 2\nACK 1\nERR 1 626164\nACK 3\nWARN 3 6869\nACK 4"
        for cancelled in [true, false] {
            let results = try #require(RustTransfer.outcomes(count: 5, upload: true, exitCode: 1,
                                                             output: output, cancelled: cancelled))
            #expect(results.map(\.succeeded) == [true, true, true, true, false])
            #expect(results[0].detail != nil && results[1].detail != nil)
            #expect(results[2].detail == nil && results[3].detail == "hi")
        }
        let download = try #require(RustTransfer.outcomes(count: 1, upload: false, exitCode: 1,
                                                         output: "ACK 0\n", cancelled: false))
        #expect(!download[0].succeeded)
    }
}
