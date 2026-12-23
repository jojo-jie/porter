import Foundation
import Testing
@testable import PorterApp

struct TransferHistoryMetricsTests {
    @Test @MainActor func legacyAndMeasuredRecordsSurviveReloadTogether() throws {
        let suite = "porter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacy = """
        [{"id":"\(UUID().uuidString)","date":0,"host":"fixture","operation":"upload",
          "remotePath":"~","localPath":"item","outcome":"cancelled","message":"已取消"}]
        """
        defaults.set(Data(legacy.utf8), forKey: "porter.transferHistory")
        let store = TransferHistoryStore(defaults: defaults)
        let original = try #require(store.records.first)
        #expect(original.metrics == nil)
        #expect(original.outcome == .cancelled)

        let entries = [
            TransferHistoryRecord(host: "fixture", operation: .download, remotePath: "~/one",
                localPath: "one", outcome: .success, message: "下载完成",
                metrics: TransferMetrics(engineLabel: "Rust · 8 路", fallbackReason: nil, duration: 3, bytes: 1024)),
            TransferHistoryRecord(host: "fixture", operation: .upload, remotePath: "~/two",
                localPath: "two", outcome: .failure, message: "上传失败",
                metrics: TransferMetrics(engineLabel: "OpenSSH", fallbackReason: "文件超过 256 KiB", duration: 1, bytes: nil))
        ]
        store.add(contentsOf: entries)
        let reloaded = TransferHistoryStore(defaults: defaults)
        #expect(reloaded.records == [entries[1], entries[0], original])
        #expect(reloaded.records.first?.metrics?.speedText == nil)
    }
}
