import Foundation

/// Watches both the file and its directory so atomic saves and file creation remain observable.
@MainActor
final class SSHConfigFileWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var debounceTask: Task<Void, Never>?
    private var configURL: URL?
    private var generation = UUID()
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void = {
        NotificationCenter.default.post(name: .porterRefreshHosts, object: nil)
    }) {
        self.onChange = onChange
    }

    func watch(configURL: URL) {
        stop()
        self.configURL = configURL
        installSources()
    }

    func stop() {
        generation = UUID()
        debounceTask?.cancel()
        debounceTask = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        configURL = nil
    }

    private func installSources() {
        guard let configURL else { return }
        addSource(for: configURL)
        // If the config directory does not exist yet, watch its nearest existing ancestor.
        var directory = configURL.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
            directory.deleteLastPathComponent()
        }
        addSource(for: directory)
    }

    private func addSource(for url: URL) {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let token = generation
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .link, .rename, .delete, .revoke],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { @Sendable [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.scheduleRefresh()
            }
        }
        // The dispatch source is the sole owner of fd. Closing in stop() as well can
        // close a descriptor already reused by another file or subprocess.
        source.setCancelHandler { @Sendable in close(fd) }
        sources.append(source)
        source.resume()
    }

    private func scheduleRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            guard let self, let configURL = self.configURL else { return }
            self.watch(configURL: configURL)
            self.onChange()
        }
    }

    deinit {
        debounceTask?.cancel()
        sources.forEach { $0.cancel() }
    }
}
