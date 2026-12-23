import Foundation

/// Snapshot taken once per transfer so settings changes affect only subsequent work.
struct TransferEnginePreferences: Sendable {
    enum Engine: String {
        case automatic
        case openSSH
        case rust
    }

    static let engineKey = "porter.transferEngine"
    static let concurrencyKey = "porter.rustConcurrency"
    static let supportedConcurrency = [2, 4, 8, 16, 32]
    static let defaultConcurrency = 8

    static let smallFileLimit: UInt64 = 256 * 1024

    let engine: Engine
    let concurrency: Int

    static var current: Self { Self(defaults: .standard) }

    init(defaults: UserDefaults) {
        engine = defaults.string(forKey: Self.engineKey).flatMap(Engine.init(rawValue:)) ?? .automatic
        concurrency = Self.normalizedConcurrency(defaults.integer(forKey: Self.concurrencyKey))
    }

    static func normalizedConcurrency(_ value: Int) -> Int {
        supportedConcurrency.contains(value) ? value : defaultConcurrency
    }
}
