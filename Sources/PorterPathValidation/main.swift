import Foundation
import PorterCore

private func posixSingleQuotedForTest(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    guard actual == expected else {
        fatalError("\(message): expected \(expected), got \(actual)")
    }
}

expectEqual(RemoteShellPath.changeDirectoryCommand(for: ""), #"cd "$HOME""#, "empty path uses home")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "~"), #"cd "$HOME""#, "tilde path uses home")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "~/uploads"), #"cd "$HOME"/'uploads'"#, "home-relative path is quoted")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "~/two words/it's"), #"cd "$HOME"/'two words/it'"'"'s'"#, "home-relative path escapes quotes")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "/var/www/app"), #"cd '/var/www/app'"#, "absolute path is quoted")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "relative path/it's"), #"cd 'relative path/it'"'"'s'"#, "relative path escapes quotes")
expectEqual(RemoteShellPath.changeDirectoryCommand(for: "-dash"), #"cd ./'-dash'"#, "dash-prefixed relative path is not treated as an option")

let webInner = RemoteShellPath.changeDirectoryCommand(for: "/var/www/app") + " && exec bash -i"
let webB64 = Data(webInner.utf8).base64EncodedString()
let webRemote = "bash -lc \"$(printf %s \(posixSingleQuotedForTest(webB64)) | base64 -d)\""
let webExpected =
    "ssh -t -- \(posixSingleQuotedForTest("web")) \(posixSingleQuotedForTest(webRemote))"
expectEqual(
    PorterSSHInteractiveCommand.localShellInvocation(hostAlias: "web", remotePath: "/var/www/app", configPath: nil),
    webExpected,
    "ssh invocation uses base64-wrapped remote script for paths with quotes"
)

let edgeInner = RemoteShellPath.changeDirectoryCommand(for: "~/two words/it's") + " && exec bash -i"
let edgeB64 = Data(edgeInner.utf8).base64EncodedString()
let edgeRemote = "bash -lc \"$(printf %s \(posixSingleQuotedForTest(edgeB64)) | base64 -d)\""
let edgeExpected =
    "ssh -t -- \(posixSingleQuotedForTest("edge-host")) \(posixSingleQuotedForTest(edgeRemote))"
expectEqual(
    PorterSSHInteractiveCommand.localShellInvocation(hostAlias: "edge-host", remotePath: "~/two words/it's", configPath: nil),
    edgeExpected,
    "ssh invocation base64-wraps home-relative cd with embedded quotes"
)

expectEqual(
    RemoteShellPath.moveItemShellCommand(from: "/tmp/a b", to: "/tmp/c'd"),
    #"mv -- '/tmp/a b' '/tmp/c'"'"'d'"#,
    "move command quotes paths and uses --"
)

expectEqual(
    RemoteShellPath.removeItemShellCommand(path: "/tmp/a b", recursive: false),
    #"rm -f -- '/tmp/a b'"#,
    "remove file command quotes path and uses --"
)

expectEqual(
    RemoteShellPath.removeItemShellCommand(path: "/tmp/c'd", recursive: true),
    #"rm -rf -- '/tmp/c'"'"'d'"#,
    "remove directory command quotes path and uses --"
)

expectEqual(
    RemoteShellPath.createDirectoryShellCommand(path: "/tmp/a b"),
    "if test -e '/tmp/a b' || test -L '/tmp/a b'; then exit 2; fi\nmkdir -- '/tmp/a b'",
    "create directory probes existence and quotes path"
)

expectEqual(
    RemoteShellPath.createEmptyFileShellCommand(path: "~/new file"),
    "if test -e \"$HOME\"/'new file' || test -L \"$HOME\"/'new file'; then exit 2; fi\n(set -C; : > \"$HOME\"/'new file')",
    "create empty file probes home-relative path and quotes tail"
)

expectEqual(
    RemoteShellPath.shellSingleQuoted("a'b"),
    "'a'\"'\"'b'",
    "public shell single quote helper escapes single quote"
)

expectEqual(
    RemoteShellPath.remotePathShellArgument(for: "-leading"),
    "./'-leading'",
    "public remote path shell argument protects dash-leading path"
)

expectEqual(RemoteShellPath.moveItemShellCommand(from: "~/old", to: "~/new"),
            #"mv -- "$HOME"/'old' "$HOME"/'new'"#, "move expands home-relative paths")
expectEqual(RemoteShellPath.removeItemShellCommand(path: "~/old", recursive: false),
            #"rm -f -- "$HOME"/'old'"#, "remove expands home-relative paths")

expectEqual(RemotePathCodec.split(""), ["~"], "empty input splits to home")
expectEqual(RemotePathCodec.split("~"), ["~"], "tilde splits to home")
expectEqual(RemotePathCodec.split("~/uploads"), ["~", "uploads"], "home-relative input splits into components")
expectEqual(RemotePathCodec.split("/var/www/app"), ["/", "var", "www", "app"], "absolute input splits into components")
expectEqual(RemotePathCodec.join(["~", "two words", "it's"]), "~/two words/it's", "home-relative components join")
expectEqual(RemotePathCodec.join(["/", "var", "www", "app"]), "/var/www/app", "absolute components join")
expectEqual(
    RemotePathCodec.resolve("logs/archive", against: ["~", "uploads"]),
    ["~", "uploads", "logs", "archive"],
    "relative typed path resolves under current directory"
)
expectEqual(
    RemotePathCodec.resolve("../shared/./assets", against: ["/", "var", "www", "app"]),
    ["/", "var", "www", "shared", "assets"],
    "relative typed path normalizes parent and dot segments"
)
expectEqual(
    RemotePathCodec.resolve("/srv/releases", against: ["~", "uploads"]),
    ["/", "srv", "releases"],
    "absolute typed path replaces current directory"
)

expectEqual(PorterSFTPBatch.batchQuotedPath("/tmp/a"), "\"/tmp/a\"", "sftp batch quotes plain path")
expectEqual(PorterSFTPBatch.batchQuotedPath("/tmp/a\\\"b"), "\"/tmp/a\\\\\\\"b\"", "sftp batch escapes quotes and backslashes")

expectEqual(
    try PorterSFTPBatch.buildMultiUploadScript(
        remoteDirectory: "/var/www",
        items: [
            PorterSFTPBatch.UploadItem(localAbsolutePath: "/tmp/a.txt", isDirectory: false),
            PorterSFTPBatch.UploadItem(localAbsolutePath: "/tmp/pkg", isDirectory: true),
        ]
    ),
    """
    cd "/var/www"
    put -p "/tmp/a.txt"
    put -pr "/tmp/pkg"

    """,
    "multi upload uses one cd and multiple puts"
)

let probeScript = RemoteShellPath.batchItemExistenceProbeScript(paths: ["~/uploads/a", "/var/www/app"])
expectEqual(
    probeScript,
    """
    set +e
    if test -e "$HOME"/'uploads/a' || test -L "$HOME"/'uploads/a'; then echo "PORTER_EXISTS 0 1"; else echo "PORTER_EXISTS 0 0"; fi
    if test -e '/var/www/app' || test -L '/var/www/app'; then echo "PORTER_EXISTS 1 1"; else echo "PORTER_EXISTS 1 0"; fi
    """,
    "batch existence probe emits indexed markers"
)
let probeOutput = """
PORTER_EXISTS 0 1
PORTER_EXISTS 1 0
"""
let parsedExistence = RemoteShellPath.parseBatchExistenceProbeOutput(probeOutput, count: 2)
guard parsedExistence.count == 2, parsedExistence[0] == true, parsedExistence[1] == false else {
    fatalError("batch existence parser maps markers to booleans: \(parsedExistence)")
}

expectEqual(
    RemotePathCodec.childPath(in: "~/uploads", name: "readme.txt"),
    "~/uploads/readme.txt",
    "child path under home directory"
)
expectEqual(
    RemotePathCodec.childPath(in: "/var/www/app", name: "index.html"),
    "/var/www/app/index.html",
    "child path under absolute directory"
)
expectEqual(
    RemoteShellPath.itemExistsTestLine(for: "~/uploads/readme.txt"),
    #"test -e "$HOME"/'uploads/readme.txt' || test -L "$HOME"/'uploads/readme.txt'"#,
    "exists probe quotes home-relative path"
)
expectEqual(
    RemoteShellPath.itemExistsTestLine(for: "/var/www/app"),
    #"test -e '/var/www/app' || test -L '/var/www/app'"#,
    "exists probe quotes absolute path"
)

let listingOutput = """
/srv/app
___PORTER_LS_BEGIN___
total 16
-rw-r--r-- 1 deploy staff 128 2026-06-01 09:30 zeta.txt
drwxr-xr-x 2 deploy staff 4096 2026-06-01 09:31 assets
lrwxrwxrwx 1 deploy staff 11 2026-06-01 09:32 current -> releases/v1

"""
switch RemoteListingParser.parseOutput(listingOutput, segmentsSnapshot: ["/", "srv", "app"]) {
case .success(let pwd, let entries):
    expectEqual(pwd, "/srv/app", "listing parser reads pwd before marker")
    expectEqual(entries.map(\.name), ["..", "assets", "current", "zeta.txt"], "listing parser sorts directories first")
    expectEqual(entries[1].kindLabel, "文件夹", "listing parser labels directories")
    expectEqual(entries[2].kindLabel, "符号链接", "listing parser labels symlinks")
    expectEqual(entries[2].navigable, false, "listing parser treats symlink rows as non-navigable")
    expectEqual(entries[3].modifiedDisplay, "2026-06-01 09:30", "listing parser reads GNU long-iso mtime")
case .invalidFormat:
    fatalError("listing parser should parse GNU long-iso output")
}
switch RemoteListingParser.parseOutput(listingOutput, segmentsSnapshot: ["~"]) {
case .success(_, let entries):
    expectEqual(entries.map(\.name), ["assets", "current", "zeta.txt"], "listing parser omits parent at root-ish stop")
case .invalidFormat:
    fatalError("listing parser should parse root-ish listing output")
}

let legacyListingEntries = RemoteListingParser.parseLSLines(
    """
    drwxr-xr-x 2 deploy staff 4096 Jun 1 09:31 App Assets
    -rw-r--r-- 1 deploy staff 12 Jun 1 2025 notes file.txt
    """
)
expectEqual(legacyListingEntries.map(\.name), ["App Assets", "notes file.txt"], "listing parser preserves spaces in legacy names")
expectEqual(legacyListingEntries[0].isDirectory, true, "legacy listing parser marks directories")
expectEqual(
    RemoteListingParser.parseOutput("missing marker", segmentsSnapshot: ["~"]),
    .invalidFormat,
    "listing parser rejects output without marker"
)
let missingPathMessage = RemoteListingParser.humanReadableSSHFailure(
    exitCode: 1,
    output: "cd: /srv/missing: No such file or directory",
    attemptedPath: "/srv/missing"
)
guard missingPathMessage.contains("远端路径不存在") else {
    fatalError("listing failure formatter explains missing paths: \(missingPathMessage)")
}
let deniedPathMessage = RemoteListingParser.humanReadableSSHFailure(
    exitCode: 1,
    output: "cd: /root: Permission denied",
    attemptedPath: "/root"
)
guard deniedPathMessage.contains("没有权限") else {
    fatalError("listing failure formatter explains permission errors: \(deniedPathMessage)")
}

let operationSuccess = RemoteOperationResult(status: .success, message: "done")
expectEqual(operationSuccess.succeeded, true, "operation result exposes success")
expectEqual(operationSuccess.wasCancelled, false, "successful operation is not cancelled")
let operationFailure = RemoteOperationResult(status: .failure(exitCode: 1), message: "failed")
expectEqual(operationFailure.succeeded, false, "failed operation is not success")
expectEqual(operationFailure.wasCancelled, false, "failed operation is not cancellation")
let operationCancelled = RemoteOperationResult(status: .cancelled, message: "cancelled")
expectEqual(operationCancelled.succeeded, false, "cancelled operation is not success")
expectEqual(operationCancelled.wasCancelled, true, "operation result exposes cancellation")
let emptyFailure = RemoteOperationResult.subprocessFailure(prefix: "删除失败", exitCode: 1, output: "")
expectEqual(emptyFailure.message, "删除失败（退出码 1）。", "subprocess failure formats empty output")
expectEqual(emptyFailure.detail, nil, "subprocess failure has no detail for empty output")
let verboseFailure = RemoteOperationResult.subprocessFailure(
    prefix: "重命名失败",
    exitCode: 2,
    output: "one\r\ntwo\nthree\nfour\nfive"
)
expectEqual(
    verboseFailure.message,
    "重命名失败（退出码 2）：\none\ntwo\nthree\nfour",
    "subprocess failure normalizes CRLF and truncates output"
)
expectEqual(verboseFailure.detail, "one\ntwo\nthree\nfour", "subprocess failure keeps truncated detail")

guard RemoteFileNameValidation.validatePortableFileName("readme.txt") == nil else {
    fatalError("normal file name validates")
}
guard RemoteFileNameValidation.validatePortableFileName("") == .empty else {
    fatalError("empty name")
}
guard RemoteFileNameValidation.validatePortableFileName("  ") == .hasInvisibleEdgeWhitespace else {
    fatalError("whitespace-only should hit edge rule, not silent trim")
}
guard RemoteFileNameValidation.validatePortableFileName("ok ") == .hasInvisibleEdgeWhitespace else {
    fatalError("trailing ASCII space must be rejected explicitly")
}
guard RemoteFileNameValidation.validatePortableFileName(".") == .reservedAlias else {
    fatalError("dot alias rejected")
}
guard RemoteFileNameValidation.validatePortableFileName("..") == .reservedAlias else {
    fatalError("dotdot alias rejected")
}
guard RemoteFileNameValidation.validatePortableFileName(".hidden") == nil else {
    fatalError("dot-prefixed real name allowed")
}
guard RemoteFileNameValidation.validatePortableFileName("a/b") == .forbiddenCharacterOrControl else {
    fatalError("slash rejected in single component")
}
guard RemoteFileNameValidation.validatePortableFileName(#"a\b"#) == .forbiddenCharacterOrControl else {
    fatalError("backslash rejected for Windows/SMB portability")
}
guard RemoteFileNameValidation.validatePortableFileName("a\nb") == .forbiddenCharacterOrControl else {
    fatalError("newline rejected")
}
guard RemoteFileNameValidation.validatePortableFileName("a:b") == .forbiddenCharacterOrControl else {
    fatalError("colon rejected for Windows / streams")
}
guard RemoteFileNameValidation.validatePortableFileName("name.") == .trailingPeriodDisallowedOnWindows else {
    fatalError("trailing period rejected for Windows")
}
guard RemoteFileNameValidation.validatePortableFileName("CON.txt") == .windowsReservedDeviceName else {
    fatalError("windows reserved base name with extension")
}
guard RemoteFileNameValidation.validatePortableFileName("nul") == .windowsReservedDeviceName else {
    fatalError("windows reserved short name")
}
guard RemoteFileNameValidation.validatePortableFileName("notcon") == nil else {
    fatalError("non-reserved prefix should pass")
}
guard RemoteFileNameValidation.validatePortableFileName(String(repeating: "x", count: 256))
    == .utf8TooLong(maxUTF8Bytes: 255)
else {
    fatalError("overlong UTF-8 length rejected")
}

expectEqual(RemoteEditCache.sanitizedHostFolderName("my/host:22"), "my_host_22", "host folder sanitizes slashes and colons")
expectEqual(RemoteEditCache.sanitizedHostFolderName(""), "_", "empty host folder becomes underscore")
expectEqual(RemoteEditCache.sanitizedHostFolderName(".."), "_..", "dot-dot host folder is escaped")
expectEqual(
    RemoteEditCache.remotePathHash(RemoteEditCache.canonicalCachePath("~/proj/")),
    RemoteEditCache.remotePathHash(RemoteEditCache.canonicalCachePath("~/proj")),
    "canonical cache path ignores trailing slash"
)
expectEqual(RemoteEditCache.remotePathHash("/var/www/app"), RemoteEditCache.remotePathHash("/var/www/app"), "remote path hash is stable")
expectEqual(RemoteEditCache.formattedMegabytes(forBytes: 0), "0.0 MB", "zero bytes formats as megabytes")
expectEqual(RemoteEditCache.formattedMegabytes(forBytes: 1_048_576), "1.0 MB", "one binary megabyte formats with one decimal")

let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("porter-cache-test-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let sampleFile = tempRoot.appendingPathComponent("sample.txt")
    try "hello".write(to: sampleFile, atomically: true, encoding: .utf8)
    let measured = RemoteEditCache.directorySize(at: tempRoot)
    guard measured > 0 else {
        fatalError("directory size should count regular files")
    }
    try FileManager.default.removeItem(at: sampleFile)
    expectEqual(RemoteEditCache.directorySize(at: tempRoot), 0, "empty directory reports zero size")
} catch {
    fatalError("cache size test failed: \(error)")
}

let sshConfigTempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-ssh-config-test-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: sshConfigTempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: sshConfigTempRoot) }

    let configURL = sshConfigTempRoot.appendingPathComponent("config")
    let includeDirectory = sshConfigTempRoot.appendingPathComponent("includes", isDirectory: true)
    try FileManager.default.createDirectory(at: includeDirectory, withIntermediateDirectories: true)

    try """
    Host app
      HostName=app.internal
      User deploy
      Port 2201

    Include=includes/*.conf

    Host *
      User wildcard

    Host github
      HostName github.com
      User git

    Host !blocked
      HostName blocked.internal
    """.write(to: configURL, atomically: true, encoding: .utf8)

    try """
    Host quoted
      HostName "host#with-comment-marker"
      User "deploy user" # real comment
      Port 2222
    """.write(to: includeDirectory.appendingPathComponent("quoted.conf"), atomically: true, encoding: .utf8)

    try """
    Include ../config

    Host nested
      HostName nested.internal
    """.write(to: includeDirectory.appendingPathComponent("nested.conf"), atomically: true, encoding: .utf8)

    let hosts = SSHConfigParser.loadHosts(configURL: configURL)
    expectEqual(hosts.map(\.name), ["app", "nested", "quoted"], "ssh config parser expands includes and filters aliases")

    guard let appHost = hosts.first(where: { $0.name == "app" }) else {
        fatalError("app host parsed")
    }
    expectEqual(appHost.hostName, "app.internal", "ssh config parser reads hostname")
    expectEqual(appHost.user, "deploy", "ssh config parser reads user")
    expectEqual(appHost.port, "2201", "ssh config parser reads port")

    guard let quotedHost = hosts.first(where: { $0.name == "quoted" }) else {
        fatalError("quoted host parsed")
    }
    expectEqual(quotedHost.hostName, "host#with-comment-marker", "ssh config parser unquotes host value and preserves quoted hash")
    expectEqual(quotedHost.user, "deploy user", "ssh config parser unquotes values and strips comments outside quotes")
    expectEqual(quotedHost.port, "2222", "ssh config parser reads included port")
} catch {
    fatalError("ssh config parser test failed: \(error)")
}

let duplicateConfigTempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-ssh-config-duplicate-test-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: duplicateConfigTempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: duplicateConfigTempRoot) }

    let configURL = duplicateConfigTempRoot.appendingPathComponent("config")
    try """
    Host duplicate
      HostName first.internal

    Host duplicate
      HostName second.internal
    """.write(to: configURL, atomically: true, encoding: .utf8)

    let hosts = SSHConfigParser.loadHosts(configURL: configURL)
    expectEqual(hosts.count, 1, "ssh config parser de-duplicates aliases")
    expectEqual(hosts.first?.name, "duplicate", "ssh config parser keeps duplicate alias name")
    expectEqual(hosts.first?.hostName, "first.internal", "ssh config parser keeps first duplicate host")
} catch {
    fatalError("ssh config duplicate parser test failed: \(error)")
}


// Execute generated shell commands instead of only snapshotting their spelling.
let shellTempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-shell-test-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: shellTempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: shellTempRoot) }
    let file = shellTempRoot.appendingPathComponent("space ' quote * [glob] $literal ; file")
    let missing = shellTempRoot.appendingPathComponent("missing")
    let link = shellTempRoot.appendingPathComponent("dangling-link")
    try "keep this content".write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
    let probe = PorterSubprocess.run(
        executable: "/bin/sh",
        arguments: ["-c", RemoteShellPath.batchItemExistenceProbeScript(paths: [file.path, missing.path, link.path])]
    )
    expectEqual(probe.exitCode, 0, "existence probes run in POSIX sh")
    expectEqual(RemoteShellPath.parseBatchExistenceProbeOutput(probe.output, count: 3),
                [true, false, true], "existence probes detect files and dangling symlinks")
    let paths = Array(repeating: [file.path, missing.path, link.path], count: 400).flatMap { $0 } + [file.path + " "]
    let chunks = RemoteShellPath.existenceProbes(paths: paths)
    expectEqual(chunks.count > 1, true, "split long argument lists")
    let states = chunks.flatMap { chunk -> [Bool?] in
        expectEqual(chunk.command.utf8.count <= 65_536, true, "limit escaped command bytes")
        let result = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", chunk.command])
        expectEqual(result.exitCode, 0, "run chunk in POSIX shell")
        return RemoteShellPath.parseBatchExistenceProbeOutput(result.output, count: chunk.count)
    }
    expectEqual(states, paths.map { $0 == file.path || $0 == link.path }, "preserve order across probes")
    let refused = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", RemoteShellPath.createEmptyFileShellCommand(path: file.path)])
    expectEqual(refused.exitCode, 2, "create file rejects existing paths")
    expectEqual(try String(contentsOf: file, encoding: .utf8), "keep this content", "create file preserves existing contents")
    let refusedLink = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", RemoteShellPath.createEmptyFileShellCommand(path: link.path)])
    expectEqual(refusedLink.exitCode, 2, "create file rejects dangling symlinks")
    expectEqual(FileManager.default.fileExists(atPath: missing.path), false, "create does not follow dangling symlinks")
    let created = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", RemoteShellPath.createEmptyFileShellCommand(path: missing.path)])
    expectEqual(created.exitCode, 0, "create file succeeds for new paths")
    expectEqual(try Data(contentsOf: missing).count, 0, "new file is empty")
    let directory = shellTempRoot.appendingPathComponent("new-directory")
    let mkdir = RemoteShellPath.createDirectoryShellCommand(path: directory.path)
    expectEqual(PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", mkdir]).exitCode, 0, "create directory succeeds")
    expectEqual(PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", mkdir]).exitCode, 2, "create directory rejects existing directories")
} catch {
    fatalError("shell execution validation failed: \(error)")
}

for unsafePath in ["/tmp/a\n!touch injected", "/tmp/a\rput other", "/tmp/a\0b"] {
    do {
        _ = try PorterSFTPBatch.buildUploadScript(remoteDirectory: unsafePath, localAbsolutePath: "/tmp/file", isDirectory: false)
        fatalError("upload remote path must reject command delimiters")
    } catch PorterSFTPBatch.ScriptError.unsupportedPath {} catch { fatalError("unexpected error: \(error)") }
    do {
        _ = try PorterSFTPBatch.buildUploadScript(remoteDirectory: "/tmp", localAbsolutePath: unsafePath, isDirectory: false)
        fatalError("upload local path must reject command delimiters")
    } catch PorterSFTPBatch.ScriptError.unsupportedPath {} catch { fatalError("unexpected error: \(error)") }
    for unsafeIsRemote in [false, true] {
        do {
            _ = try PorterSFTPBatch.buildDownloadScript(
                remotePath: unsafeIsRemote ? unsafePath : "/tmp/file",
                localDestinationDirectory: unsafeIsRemote ? "/tmp" : unsafePath,
                remoteIsDirectory: false
            )
            fatalError("download paths must reject command delimiters")
        } catch PorterSFTPBatch.ScriptError.unsupportedPath {} catch { fatalError("unexpected error: \(error)") }
    }
}

// The system SFTP server runs locally over pipes: no network, user config or SSH credentials.
let sftpTempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-sftp-test-\(UUID().uuidString)", isDirectory: true)
do {
    defer { try? FileManager.default.removeItem(at: sftpTempRoot) }
    let source = sftpTempRoot.appendingPathComponent("source")
    let remote = sftpTempRoot.appendingPathComponent("remote")
    let destination = sftpTempRoot.appendingPathComponent("destination")
    for folder in [source, remote, destination] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let names = ["space ' quote.txt", "a*.txt", "abc.txt", "bracket[1].txt", "double\"quote.txt", "back\\slash.txt", "~$literal;name"]
    for name in names {
        try name.write(to: source.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    let items = names.filter { $0 != "abc.txt" }.map {
        PorterSFTPBatch.UploadItem(localAbsolutePath: source.appendingPathComponent($0).path, isDirectory: false)
    }
    let upload = try PorterSFTPBatch.buildMultiUploadScript(remoteDirectory: remote.path, items: items)
    let uploadResult = PorterSubprocess.run(executable: "/usr/bin/sftp", arguments: ["-D", "/usr/libexec/sftp-server", "-b", "-"], stdin: upload)
    expectEqual(uploadResult.exitCode, 0, "local SFTP upload succeeds: \(uploadResult.output)")
    expectEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path).sorted(),
                names.filter { $0 != "abc.txt" }.sorted(), "quoted upload paths do not expand wildcards")
    for name in names where name != "abc.txt" {
        let download = try PorterSFTPBatch.buildDownloadScript(remotePath: remote.appendingPathComponent(name).path,
                                                              localDestinationDirectory: destination.path, remoteIsDirectory: false)
        let result = PorterSubprocess.run(executable: "/usr/bin/sftp", arguments: ["-D", "/usr/libexec/sftp-server", "-b", "-"], stdin: download)
        expectEqual(result.exitCode, 0, "local SFTP download succeeds: \(result.output)")
        expectEqual(try String(contentsOf: destination.appendingPathComponent(name), encoding: .utf8), name, "SFTP literal filename roundtrip")
    }
} catch {
    fatalError("local SFTP validation failed: \(error)")
}

let configBoundaryRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-config-boundary-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: configBoundaryRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: configBoundaryRoot) }
    let config = configBoundaryRoot.appendingPathComponent("config")
    try """
    Host sample
      User first
      User second
    Match host other
      HostName unrelated.invalid
      User conditional
    Host next
      User next-user
    """.write(to: config, atomically: true, encoding: .utf8)
    let hosts = SSHConfigParser.loadHosts(configURL: config)
    expectEqual(hosts.first(where: { $0.name == "sample" })?.user, "first", "config keeps first obtained parameter")
    expectEqual(hosts.first(where: { $0.name == "sample" })?.hostName, nil, "Match metadata does not leak into previous Host")
    expectEqual(hosts.first(where: { $0.name == "next" })?.user, "next-user", "Host resumes after Match block")
} catch {
    fatalError("config boundary validation failed: \(error)")
}

let largeInput = String(repeating: "pipe input\n", count: 30_000)
let echoed = PorterSubprocess.run(executable: "/bin/cat", arguments: [], stdin: largeInput)
expectEqual(echoed.exitCode, 0, "large stdin exits successfully")
expectEqual(echoed.output, largeInput, "large stdin is drained without pipe deadlock")
let earlyExit = PorterSubprocess.run(executable: "/usr/bin/true", arguments: [], stdin: largeInput)
guard earlyExit.exitCode != 0 else {
    fatalError("failed stdin delivery must not be reported as success")
}
let noisyChild = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", #"i=0; while [ "$i" -lt 3000 ]; do printf 'stdout-0123456789abcdefghijk\n'; printf 'stderr-0123456789abcdefghijk\n' >&2; i=$((i+1)); done"#])
expectEqual(noisyChild.exitCode, 0, "concurrent stdout/stderr draining succeeds")
expectEqual(noisyChild.output.components(separatedBy: "stdout-").count - 1, 3000, "all stdout records survive pipe backpressure")
expectEqual(noisyChild.output.components(separatedBy: "stderr-").count - 1, 3000, "all stderr records survive pipe backpressure")
let invalidUTF8 = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", #"printf 'before\377after'"#])
expectEqual(invalidUTF8.output, "before�after", "invalid UTF-8 preserves surrounding subprocess diagnostics")
let cancelledBeforeLaunch = PorterSubprocessCancellation()
cancelledBeforeLaunch.cancel()
let prevented = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", "echo must-not-run"], cancellation: cancelledBeforeLaunch)
expectEqual(prevented.exitCode, 130, "pre-cancellation prevents launch")
expectEqual(prevented.wasCancelled, true, "pre-cancellation is reported")
let cancelMarker = FileManager.default.temporaryDirectory.appendingPathComponent("porter-cancel-\(UUID().uuidString)")
let cancellable = Task {
    await PorterSubprocess.runAsync(executable: "/bin/sh", arguments: ["-c", "touch \(RemoteShellPath.shellSingleQuoted(cancelMarker.path)); exec /bin/sleep 20"])
}
for _ in 0..<200 where !FileManager.default.fileExists(atPath: cancelMarker.path) {
    try await Task.sleep(for: .milliseconds(10))
}
expectEqual(FileManager.default.fileExists(atPath: cancelMarker.path), true, "cancellation test child starts")
let cancellationStart = Date()
cancellable.cancel()
let cancelledResult = await cancellable.value
expectEqual(cancelledResult.wasCancelled, true, "Task cancellation reaches running Process")
guard Date().timeIntervalSince(cancellationStart) < 5 else {
    fatalError("Task cancellation did not promptly terminate child")
}
try? FileManager.default.removeItem(at: cancelMarker)

expectEqual(SSHConfigPathResolver.commandLineArguments(forConfigPath: nil), [], "nil config preserves system defaults")
expectEqual(SSHConfigPathResolver.commandLineArguments(forConfigPath: ""), [], "empty config preserves system defaults")
expectEqual(SSHConfigPathResolver.commandLineArguments(forConfigPath: SSHConfigPathResolver.defaultConfigPath), [], "default config omits -F to preserve system config")
expectEqual(SSHConfigPathResolver.commandLineArguments(forConfigPath: SSHConfigPathResolver.expandTilde(SSHConfigPathResolver.defaultConfigPath)), [], "expanded default config preserves system config")
let commandConfigRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("porter-command-config-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: commandConfigRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: commandConfigRoot) }
    let config = commandConfigRoot.appendingPathComponent("config space ' quote $(false); literal")
    try """
    Host fixture-alias
      HostName fixture.example.invalid
      User fixture-user
      Port 2229
    """.write(to: config, atomically: true, encoding: .utf8)
    let arguments = SSHConfigPathResolver.commandLineArguments(forConfigPath: config.path)
    expectEqual(arguments, ["-F", config.path], "custom config path stays one argv element")
    let resolved = PorterSubprocess.run(executable: "/usr/bin/ssh", arguments: ["-G"] + arguments + ["--", "fixture-alias"])
    expectEqual(resolved.exitCode, 0, "ssh -G accepts custom config without connecting")
    for line in ["hostname fixture.example.invalid", "user fixture-user", "port 2229"] {
        guard resolved.output.split(separator: "\n").contains(Substring(line)) else {
            fatalError("ssh -G must resolve custom config: \(line)")
        }
    }
    let interactive = PorterSSHInteractiveCommand.localShellInvocation(hostAlias: "fixture-alias", remotePath: "~/space ' quote", configPath: config.path)
    // Override only the shell's ssh function to inject -G, leaving generated argv intact.
    let shellResolved = PorterSubprocess.run(executable: "/bin/sh", arguments: ["-c", #"ssh() { /usr/bin/ssh -G "$@"; }; "# + interactive])
    expectEqual(shellResolved.exitCode, 0, "interactive command safely quotes custom config path")
    for line in ["hostname fixture.example.invalid", "user fixture-user", "port 2229"] {
        guard shellResolved.output.split(separator: "\n").contains(Substring(line)) else {
            fatalError("interactive ssh must resolve custom config: \(line)")
        }
    }
} catch {
    fatalError("custom config command validation failed: \(error)")
}

print("Remote path validation passed")
