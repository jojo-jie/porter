import Foundation
import PorterCore
import Testing
@testable import PorterApp

@MainActor
struct UploadRetryCancellationTests {
    private func waitForIdle(_ model: AppModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isUploading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!model.isUploading)
    }

    @Test(arguments: [true, false])
    func retrySurvivesCancellation(duringPreflight: Bool) async throws {
        let model = AppModel { urls, _, _, token, _ in
            if duringPreflight {
                let deadline = ContinuousClock.now + .seconds(2)
                while token?.isCancelled == false && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(1))
                }
                #expect(token?.isCancelled == true)
                return .init(conflictingNames: [], result: .init(status: .cancelled, message: "已取消"))
            }
            return .init(conflictingNames: urls.map(\.lastPathComponent), result: .init(status: .success, message: ""))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let urls = ["one", "two"].map { root.appendingPathComponent($0) }
        let destination = UploadDestination(host: SSHHost(name: "fixture"), remotePath: "/target", configPath: nil)
        let history = TransferHistoryStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        // Missing local files fail before any connection is attempted.
        model.upload(urls: urls, conflictStrategy: .skip, destination: destination)
        try await waitForIdle(model)
        try #require(model.failedUpload?.urls == urls)

        for _ in 0..<2 {
            model.retryFailedUpload(transferHistory: history)
            try #require(model.isUploading)
            if duringPreflight { model.cancelUpload() }
            try await waitForIdle(model)
            if !duringPreflight {
                #expect(model.pendingOverwrite?.urls == urls)
                model.pendingOverwrite = nil
                model.cancelOverwrite()
            }
            #expect(model.pendingOverwrite == nil)
            #expect(model.failedUpload?.urls == urls)
            #expect(model.failedUpload?.destination.host.name == "fixture")
            #expect(model.failedUpload?.destination.remotePath == "/target")
            #expect(history.records.isEmpty)
        }

        // A new upload must not inherit the previous retry queue.
        model.upload(urls: [urls[0]], conflictStrategy: .overwrite, destination: destination)
        if duringPreflight { model.cancelUpload() }
        try await waitForIdle(model)
        if !duringPreflight { model.cancelOverwrite() }
        #expect(model.failedUpload == nil)
    }
}
