import Foundation
import Testing
@testable import PorterApp

struct TransferEnginePreferencesTests {
    @Test func defaultsAndInvalidValuesSelectAutomatic() throws {
        let suite = "porter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = TransferEnginePreferences(defaults: defaults)
        #expect(initial.engine == .automatic)
        #expect(initial.concurrency == 8)

        defaults.set("unknown", forKey: "porter.transferEngine")
        for invalid in [-1, 0, 1, 3, 33, Int.max] {
            defaults.set(invalid, forKey: "porter.rustConcurrency")
            let preferences = TransferEnginePreferences(defaults: defaults)
            #expect(preferences.engine == .automatic)
            #expect(preferences.concurrency == 8)
        }
    }

    @Test func engineAndConcurrencyPersistIndependently() throws {
        let suite = "porter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("rust", forKey: "porter.transferEngine")
        for count in [2, 4, 8, 16, 32] {
            defaults.set(count, forKey: "porter.rustConcurrency")
            let preferences = TransferEnginePreferences(defaults: defaults)
            #expect(preferences.engine == .rust)
            #expect(preferences.concurrency == count)
        }

        defaults.set("openSSH", forKey: "porter.transferEngine")
        let preferences = TransferEnginePreferences(defaults: defaults)
        #expect(preferences.engine == .openSSH)
        #expect(preferences.concurrency == 32)
    }

    @Test func automaticOnlyAcceleratesSmallDownloadBatches() throws {
        let suite = "porter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let helper = URL(fileURLWithPath: "/fixture/helper")
        typealias Config = RustTransfer.Configuration

        defaults.set("automatic", forKey: TransferEnginePreferences.engineKey)
        let auto = TransferEnginePreferences(defaults: defaults)
        #expect(Config.forUpload(preferences: auto, helper: helper) == nil)
        #expect(Config.forDownload(preferences: auto, helper: nil) == nil)
        let batch = try #require(Config.forDownload(preferences: auto, helper: helper))
        #expect(!batch.shouldDownload(count: 1, size: 4096))
        #expect(batch.shouldDownload(count: 2, size: 262144))
        #expect(!batch.shouldDownload(count: 2, size: 262145))
        #expect(!batch.shouldDownload(count: 3, size: nil))

        defaults.set("rust", forKey: TransferEnginePreferences.engineKey)
        let manual = TransferEnginePreferences(defaults: defaults)
        #expect(Config.forUpload(preferences: manual, helper: helper) != nil)
        let rust = try #require(Config.forDownload(preferences: manual, helper: helper))
        #expect(rust.shouldDownload(count: 1, size: 262145))
        #expect(!rust.shouldDownload(count: 0, size: 4096))
        #expect(!batch.shouldDownload(count: 1, size: 262145))

        defaults.set("openSSH", forKey: TransferEnginePreferences.engineKey)
        let ssh = TransferEnginePreferences(defaults: defaults)
        #expect(Config.forUpload(preferences: ssh, helper: helper) == nil)
        #expect(Config.forDownload(preferences: ssh, helper: helper) == nil)
    }
}
