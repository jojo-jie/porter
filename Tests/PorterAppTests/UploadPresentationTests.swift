import Foundation
import PorterCore
import SwiftUI
import Testing
@testable import PorterApp

struct UploadPresentationTests {
    @Test func completionRequiresMoreThanTransferredBytes() {
        let progress = UploadProgressSnapshot(phase: .uploading, completedCount: 0, totalCount: 8, detail: nil,
            transferredBytes: 4096, totalBytes: 4096)
        #expect(progress.fraction == 1)
        #expect(progress.statusText.contains("正在确认"))
        #expect(!progress.statusText.contains("完成"))
        #expect(TransferMetrics(engineLabel: "OpenSSH", fallbackReason: nil, duration: 0, bytes: 8).speedText == nil)
        #expect(TransferMetrics(engineLabel: "OpenSSH", fallbackReason: nil, duration: .infinity, bytes: 8).speedText == nil)
    }

    @Test func mixedFailureAndCancellationKeepsTheRetrySet() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["one", "two", "three", "four"].map { folder.appendingPathComponent($0) }
        for file in files { try Data(repeating: 1, count: 256).write(to: file) }
        let outcome = await Uploader.upload(fileURLs: files, host: "fixture", remotePath: "/",
            conflictStrategy: .overwrite, configPath: nil, rust: nil, transfer: { request, _ in
                .init(exitCode: request.name == "one" ? 0 : 1, output: "", wasCancelled: request.name == "three")
            })
        let summary = try #require(outcome.summary)
        #expect(summary.cancelled)
        #expect(summary.failed == 1 && summary.unfinished == 2 && summary.succeeded == 1)
        #expect(summary.metrics?.bytes == 256)
        #expect(summary.metrics?.engineLabel == "OpenSSH")
        #expect(outcome.failedFileURLs == Array(files.dropFirst()))
    }

    @Test @MainActor func cardsFitNarrowWorkspace() throws {
        let progress = UploadProgressSnapshot(phase: .uploading, completedCount: 31, totalCount: 64, detail: nil,
            engineLabel: "Rust · 最多 32 路", currentFile: "example.json", transferredBytes: 500000,
            totalBytes: 1000000, bytesPerSecond: 250000, estimatedTimeRemaining: 2)
        let summary = UploadSummary(succeeded: 61, skipped: 1, failed: 2, unfinished: 0, cancelled: false, warnings: [],
            metrics: TransferMetrics(engineLabel: "Rust · 最多 32 路 + OpenSSH", fallbackReason: "文件超过 256 KiB",
                duration: 2, bytes: 1000000))
        let destination = UploadDestination(host: SSHHost(name: "fixture"), remotePath: "~/uploads", configPath: nil)
        for scheme in [ColorScheme.light, .dark] {
            let cards = VStack(spacing: 16) {
                UploadProgressCard(progress: progress, cancelling: false, cancel: {})
                UploadResultCard(summary: summary, destination: destination, details: "", errors: nil, retryCount: 2, retry: {})
            }.frame(width: 560).padding(20).background(Color.porterCanvas).environment(\.colorScheme, scheme)
            let view = NSHostingView(rootView: cards)
            view.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let size = view.fittingSize
            #expect(size.width == 600 && size.height >= 400)
            if let path = ProcessInfo.processInfo.environment["PORTER_CARD_PREVIEW"] {
                view.setFrameSize(size)
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = image.representation(using: .png, properties: [:])
                try png?.write(to: URL(fileURLWithPath: path + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }
}
