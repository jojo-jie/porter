import Foundation
import PorterCore

struct TransferHistoryRecord: Identifiable, Codable, Equatable {
    enum Operation: String, Codable {
        case upload
        case download

        var title: String {
            switch self {
            case .upload: "上传"
            case .download: "下载"
            }
        }
    }

    enum Outcome: String, Codable {
        case success
        case failure
        case cancelled

        var title: String {
            switch self {
            case .success: "成功"
            case .failure: "失败"
            case .cancelled: "已取消"
            }
        }
    }

    let id: UUID
    let date: Date
    let host: String
    let operation: Operation
    let remotePath: String
    let localPath: String
    let outcome: Outcome
    let message: String
    // Older records never captured engine or timing data.
    let metrics: TransferMetrics?

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        host: String,
        operation: Operation,
        remotePath: String,
        localPath: String,
        outcome: Outcome,
        message: String,
        metrics: TransferMetrics? = nil
    ) {
        self.id = id
        self.date = date
        self.host = host
        self.operation = operation
        self.remotePath = remotePath
        self.localPath = localPath
        self.outcome = outcome
        self.message = message
        self.metrics = metrics
    }
}

@MainActor
final class TransferHistoryStore: ObservableObject {
    @Published private(set) var records: [TransferHistoryRecord] {
        didSet { save() }
    }

    private let defaultsKey = "porter.transferHistory"
    private let limit = 100

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([TransferHistoryRecord].self, from: data)
        else {
            records = []
            return
        }
        records = decoded
    }

    func add(_ record: TransferHistoryRecord) {
        add(contentsOf: [record])
    }

    /// Input follows transfer order. Publish and persist once, most recent first.
    func add(contentsOf batch: [TransferHistoryRecord]) {
        guard !batch.isEmpty else { return }
        let newest = batch.suffix(limit).reversed()
        records = Array(newest) + records.prefix(limit - newest.count)
    }

    func clear() {
        records.removeAll()
    }

    static func outcome(for result: RemoteOperationResult) -> TransferHistoryRecord.Outcome {
        switch result.status {
        case .success:
            return .success
        case .failure:
            return .failure
        case .cancelled:
            return .cancelled
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
