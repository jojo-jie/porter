import Foundation
import Testing
@testable import PorterApp
@testable import PorterCore

struct OverwriteProtectionTests {
    @Test func publishRequiresOneFileName() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let staging = try DownloadStaging(destination: root)
        defer { staging.cleanup() }
        let file = staging.directory.appendingPathComponent("file")
        try Data([7]).write(to: file)
        for name in ["", ".", "..", "../file", file.path, "file\0suffix", "./file"] {
            let result = staging.publish(name, result: .init(status: .success, message: ""))
            #expect(result.message.contains("文件名无效"))
        }
        #expect(try Data(contentsOf: file) == Data([7]))
    }

    @Test(arguments: [false, true])
    func replacedStagingCannotPublishOrDeleteForeignFiles(useLink: Bool) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let staging = try DownloadStaging(destination: root)
        let moved = root.appendingPathComponent("moved")
        try Data([1]).write(to: staging.directory.appendingPathComponent("file"))
        try fm.moveItem(at: staging.directory, to: moved)
        let replacement = useLink ? root.appendingPathComponent("other") : staging.directory
        let locked = replacement.appendingPathComponent("locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        if useLink {
            try fm.createSymbolicLink(at: staging.directory, withDestinationURL: replacement)
        }
        try Data([2]).write(to: replacement.appendingPathComponent("file"))
        try Data([3]).write(to: locked.appendingPathComponent("keep"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)

        #expect(!staging.publish("file", result: .init(status: .success, message: "")).succeeded)
        #expect(staging.publish("file", result: .init(status: .cancelled, message: "")).wasCancelled)
        staging.cleanup()
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("file").path))
        #expect(fm.fileExists(atPath: staging.directory.path))
        #expect(try Data(contentsOf: moved.appendingPathComponent("file")) == Data([1]))
        #expect(try Data(contentsOf: replacement.appendingPathComponent("file")) == Data([2]))
        #expect(try Data(contentsOf: locked.appendingPathComponent("keep")) == Data([3]))
        #expect(try fm.attributesOfItem(atPath: locked.path)[.posixPermissions] as? Int == 0o555)
    }

    @Test func readOnlyDownloadCleanupAfterLateConflict() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source/folder")
        let destination = root.appendingPathComponent("target")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data([1]).write(to: source.appendingPathComponent("file"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source.path)
        let staging = try DownloadStaging(destination: destination)
        let staged = staging.directory.appendingPathComponent("folder")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path)
            staging.cleanup()
        }
        let script = try PorterSFTPBatch.buildDownloadScript(remotePath: source.path,
            localDestinationDirectory: staging.directory.path, remoteIsDirectory: true)
        let run = await PorterSFTPBatch.runProgressProcess(arguments: ["-D", "/usr/libexec/sftp-server", "-b", "-"],
            batchScript: script, cancellation: nil, currentFile: nil, expectedBytes: nil, onProgress: { _ in })
        #expect(run.exitCode == 0)
        #expect(try Data(contentsOf: staged.appendingPathComponent("file")) == Data([1]))
        let existing = destination.appendingPathComponent("folder")
        try Data([9]).write(to: existing)
        #expect(!staging.publish("folder", result: .init(status: .success, message: "")).succeeded)
        staging.cleanup()
        #expect(try fm.contentsOfDirectory(atPath: destination.path) == ["folder"])
        #expect(try Data(contentsOf: existing) == Data([9]))
    }

    @Test func cancelledCleanupDoesNotFollowLinksOrChangePublishedDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let staging = try DownloadStaging(destination: root)
        let published = root.appendingPathComponent("done")
        let partial = staging.directory.appendingPathComponent("partial")
        let nested = partial.appendingPathComponent(".nested")
        defer {
            for url in [published, partial, nested] {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
            staging.cleanup()
        }
        try fm.createDirectory(at: staging.directory.appendingPathComponent("done"), withIntermediateDirectories: false)
        #expect(staging.publish("done", result: .init(status: .success, message: "")).succeeded)
        try Data([7]).write(to: published.appendingPathComponent("keep"))
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: published)
        for url in [published, nested, partial] {
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: url.path)
        }
        #expect(staging.publish("partial", result: .init(status: .cancelled, message: "")).wasCancelled)
        staging.cleanup()
        #expect(try fm.contentsOfDirectory(atPath: root.path) == ["done"])
        #expect(try fm.attributesOfItem(atPath: published.path)[.posixPermissions] as? Int == 0o555)
        #expect(try Data(contentsOf: published.appendingPathComponent("keep")) == Data([7]))
    }

    @Test func dualDownloadRetriesOnlyLateConflict() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dst = root.appendingPathComponent("target")
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let requests = try ["first", "second", "third", "fourth"].map { name in
            let file = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
                kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: 6)
            return BrowserDownloadRequest(host: "fixture", configPath: nil, entry: entry, remotePath: file.path, destination: dst)
        }
        let conflict = dst.appendingPathComponent("second")
        let runner: RemoteDownloader.DownloadRunner = { items, session, progress in
            await RemoteDownloader.stageLane(items, session: session, onProgress: progress) { lane, _, report in
                do {
                    let scripts = try lane.map { try PorterSFTPBatch.buildDownloadScript(remotePath: $0.remotePath,
                        localDestinationDirectory: $0.destination.path, remoteIsDirectory: false) }
                    let run = await PorterSFTPBatch.runProgressProcess(arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
                        batchScript: PorterSFTPBatch.buildTrackedBatch(scripts: scripts).script, cancellation: nil,
                        currentFile: nil, expectedBytes: nil, onProgress: report)
                    #expect(run.exitCode == 0)
                    if lane.first?.entry.name == "first" {
                        #expect(lane.count == 2)
                        try Data([9]).write(to: conflict)
                    }
                } catch { Issue.record(error) }
                return lane.map { _ in RemoteOperationResult(status: .success, message: "") }
            }
        }
        let results = await RemoteDownloader.downloadAll(requests, session: nil, runner: runner)
        #expect(results.map(\.succeeded) == [true, false, true, true])
        #expect(try Data(contentsOf: conflict) == Data([9]))
        try fm.removeItem(at: conflict)
        let pending = zip(requests, results).compactMap { $1.succeeded ? nil : $0 }
        let retried = await RemoteDownloader.downloadAll(pending, session: nil, runner: runner)
        #expect(retried.map(\.succeeded) == [true])
        for request in requests {
            #expect(try Data(contentsOf: dst.appendingPathComponent(request.entry.name)) == Data(request.entry.name.utf8))
        }
    }

    @Test func caseVariantsUseOneConflictPolicy() {
        let files = ["/one/Report", "/two/REPORT", "/three/other"].map { URL(fileURLWithPath: $0) }
        let names = files.map(\.lastPathComponent)
        let fresh = Uploader.resolveConflicts(fileURLs: files, existence: [false, false, false])
        #expect(fresh.conflictingNames == ["REPORT"])
        #expect(fresh.skipIndices(for: names) == [1])
        let occupied = Uploader.resolveConflicts(fileURLs: files, existence: [true, false, false])
        #expect(occupied.skipIndices(for: names) == [0, 1])
    }

    @Test func existingTargetsAreNeverOpened() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("file")
        try Data([7]).write(to: file)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("alias"), withDestinationURL: file)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("dangling"), withDestinationURL: dir.appendingPathComponent("missing"))
        try fm.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: false)
        for name in ["file", "alias", "dangling", "folder"] {
            let result = await RemoteDownloader.download(host: "fixture.invalid", remotePath: "/" + name,
                destinationDirectory: dir, remoteIsDirectory: name == "folder")
            #expect(result.message.contains("未覆盖"))
        }
        #expect(try Data(contentsOf: file) == Data([7]))
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("missing").path))
    }

    @Test func lateConflictAndCancellationKeepOnlyConfirmedFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dst = root.appendingPathComponent("local dir")
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let names = ["a ' [*] $;", "alias", "partial"]
        let files = try names.map { name in
            let file = root.appendingPathComponent(name)
            try Data([1]).write(to: file)
            let entry = RemoteListingEntry(name: name, permissions: "", modifiedDisplay: "", sizeDisplay: "",
                kindLabel: "", fileTypeMarker: "-", isDirectory: false, navigable: false, sortKey: "", byteSize: 1)
            return BrowserDownloadRequest(host: "fixture", configPath: nil, entry: entry, remotePath: file.path, destination: dst)
        }
        let original = root.appendingPathComponent("original")
        try Data([7]).write(to: original)
        let link = dst.appendingPathComponent("alias")
        let results = await RemoteDownloader.stageLane(files[...], session: nil, onProgress: { _ in }) { lane, _, _ in
            guard let group = SmallDownloadBatch(lane, isBusy: { _ in false }) else { return [] }
            let run = await PorterSFTPBatch.runProgressProcess(arguments: ["-vvv", "-D", "/usr/libexec/sftp-server", "-b", "-"],
                batchScript: group.batch.script, cancellation: nil, currentFile: nil, expectedBytes: 3, onProgress: { _ in })
            #expect(run.exitCode == 0)
            do { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original) }
            catch { Issue.record(error) }
            return [.init(status: .success, message: ""), .init(status: .success, message: ""),
                    .init(status: .cancelled, message: "")]
        }
        #expect(results.map(\.succeeded) == [true, false, false])
        #expect(results.last?.wasCancelled == true)
        #expect(try Data(contentsOf: original) == Data([7]))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == original.path)
        #expect(try Set(fm.contentsOfDirectory(atPath: dst.path)) == Set(names.prefix(2)))
    }
}
