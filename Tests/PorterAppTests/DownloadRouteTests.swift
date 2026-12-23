import Foundation
import Testing
import PorterCore
@testable import PorterApp

struct DownloadRouteTests {
    private func request(size: UInt64?, marker: String = "-") -> BrowserDownloadRequest {
        let entry = RemoteListingEntry(name: "item", permissions: "", modifiedDisplay: "", sizeDisplay: "",
            kindLabel: "", fileTypeMarker: marker, isDirectory: marker == "d", navigable: false, sortKey: "", byteSize: size)
        return BrowserDownloadRequest(host: "fixture", configPath: nil, entry: entry,
            remotePath: "/item", destination: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    @MainActor
    @Test(arguments: [true, false])
    func rejectedPathsDoNotReportAnEngine(useRust: Bool) async throws {
        let file = request(size: 1)
        let root = file.destination
        let invalidDirectory = root.appendingPathComponent("a\nb")
        try FileManager.default.createDirectory(at: invalidDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let items = [(invalidDirectory, "/item"), (root, "/a\r\nb/item"), (root, "/a\rb/item")].map { destination, path in
            BrowserDownloadRequest(host: file.host, configPath: nil, entry: file.entry, remotePath: path, destination: destination)
        }
        var routes = [DownloadRoute?]()
        var local = Set<Int>()
        let results = await RemoteDownloader.downloadAll(items, session: nil,
            onRoute: { routes.append($0) }, onResults: { _, failures in local.formUnion(failures) },
            rust: useRust ? .init(helper: root.appendingPathComponent("unused"), concurrency: 8) : nil)
        #expect(routes == [nil, nil, nil])
        #expect(local == Set(items.indices))
        #expect(results.allSatisfy { !$0.succeeded && !$0.wasCancelled &&
            $0.message == PorterSFTPBatch.ScriptError.unsupportedPath.localizedDescription })
        #expect(try FileManager.default.contentsOfDirectory(atPath: invalidDirectory.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["a\nb"])
    }

    @MainActor
    @Test(arguments: [UInt64(1), 262145])
    func cancelledBeforeLaunchHasNoEngine(size: UInt64) async throws {
        let file = request(size: size)
        try FileManager.default.createDirectory(at: file.destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file.destination) }
        let task = Task { @MainActor in
            var routes = [DownloadRoute?]()
            var local = Set<Int>()
            let results = await RemoteDownloader.downloadAll([file], session: nil,
                onRoute: { routes.append($0) },
                onStart: { _, _ in withUnsafeCurrentTask { $0?.cancel() } },
                onResults: { _, failures in local.formUnion(failures) },
                rust: .init(helper: URL(fileURLWithPath: "/usr/bin/false"), concurrency: 8))
            #expect(results.first?.wasCancelled == true)
            #expect(routes == [nil])
            #expect(local == [0])
        }
        await task.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.destination.path).isEmpty)
    }

    @MainActor
    @Test func missingHelperDoesNotLabelAnyBatchItem() async throws {
        let file = request(size: 1)
        let root = file.destination
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let other = RemoteListingEntry(name: "other", permissions: "", modifiedDisplay: "", sizeDisplay: "",
            kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: 1)
        let second = BrowserDownloadRequest(host: file.host, configPath: nil, entry: other,
            remotePath: "/other", destination: root)
        var routes = [DownloadRoute?]()
        var local = Set<Int>()
        let results = await RemoteDownloader.downloadAll([file, second], session: nil,
            onRoute: { routes.append($0) }, onResults: { _, failures in local.formUnion(failures) },
            rust: .init(helper: root.appendingPathComponent("missing"), concurrency: 8))
        #expect(routes == [nil])
        #expect(local == [0, 1])
        #expect(results.count == 2 && results.allSatisfy { !$0.succeeded && !$0.wasCancelled })
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    @Test func launchNotificationSurvivesImmediateCancellation() async {
        let token = PorterSubprocessCancellation()
        var launches = 0
        let result = await PorterSubprocess.runAsync(executable: "/bin/sleep", arguments: ["5"],
            cancellation: token, onLaunch: {
                launches += 1
                token.cancel()
            })
        #expect(result.wasCancelled)
        #expect(launches == 1)
    }

    @Test func fallbackMatchesIntent() {
        let file = request(size: 262145)
        #expect(DownloadRoute.openSSH(for: file, requestedRust: false, unavailable: nil).reason == nil)
        #expect(DownloadRoute.openSSH(for: file, requestedRust: false, unavailable: "缺少辅助程序").reason == "缺少辅助程序")
        #expect(DownloadRoute.openSSH(for: file, requestedRust: true, unavailable: nil).reason == "当前路径或目标不适用 Rust")
        #expect(DownloadRoute.openSSH(for: request(size: nil, marker: "d"), requestedRust: true, unavailable: nil)
            .reason?.contains("目录") == true)
    }

    @Test func onlyCompletedRegularFilesContributeToRate() {
        let route = DownloadRoute(engine: "OpenSSH", reason: nil)
        let success = RemoteOperationResult(status: .success, message: "")
        let cancelled = RemoteOperationResult(status: .cancelled, message: "")
        let requests = [request(size: 2048), request(size: 4096), request(size: nil, marker: "d")]
        let metrics = route.metrics([(0, success), (1, cancelled)], requests: requests, duration: 2)
        #expect(metrics.bytes == 2048)
        #expect(metrics.speedText != nil)
        #expect(route.metrics([(0, success), (2, success)], requests: requests, duration: 2).speedText == nil)
        #expect(route.metrics([(0, success)], requests: [request(size: UInt64.max)], duration: 2).speedText == nil)
    }

    @MainActor
    @Test(arguments: [true, false])
    func localConflictNeverReportsAnEngine(useRust: Bool) async throws {
        let file = request(size: 1)
        let destination = file.destination
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let existing = destination.appendingPathComponent(file.entry.name)
        try Data([7]).write(to: existing)
        var routes = [DownloadRoute?]()
        var local = Set<Int>()
        let results = await RemoteDownloader.downloadAll([file], session: nil,
            onRoute: { routes.append($0) }, onResults: { _, failures in local = failures },
            rust: useRust ? .init(helper: destination.appendingPathComponent("unused"), concurrency: 8) : nil)
        #expect(routes == [nil])
        #expect(local == [0])
        #expect(results.first?.message.contains("未覆盖") == true)
        #expect(try Data(contentsOf: existing) == Data([7]))
    }

    @MainActor
    @Test func missingStagingParentDoesNotReportRust() async {
        let file = request(size: 1)
        var routes = [DownloadRoute?]()
        let results = await RemoteDownloader.downloadAll([file], session: nil,
            onRoute: { routes.append($0) }, rust: .init(helper: file.destination, concurrency: 8))
        #expect(routes == [nil])
        #expect(results.first?.succeeded == false)
    }

    @MainActor
    @Test func busyItemDoesNotInheritPreviousRoute() async {
        var routes = [DownloadRoute?]()
        let items = [request(size: 1), request(size: 2)]
        let results = await RemoteDownloader.downloadAll(items, session: nil, isBusy: { $0.entry.byteSize == 2 },
            onRoute: { routes.append($0) }, runner: { _, _, _ in [.init(status: .success, message: "")] })
        #expect(results.map(\.succeeded) == [true, false])
        #expect(routes == [DownloadRoute(engine: "OpenSSH", reason: nil), nil])
    }
}
