import Foundation
import UniformTypeIdentifiers

enum DroppedFileURLLoader {
    static func loadURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let urlStore = LockedURLStore()

        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                guard let url = decodeURL(from: item) else { return }
                urlStore.append(url)
            }
        }

        group.notify(queue: .main) {
            Task { @MainActor in
                completion(urlStore.snapshot())
            }
        }
    }

    private static func decodeURL(from item: NSSecureCoding?) -> URL? {
        if let data = item as? Data,
           let decoded = String(data: data, encoding: .utf8) {
            return URL(string: decoded)
        }
        return item as? URL
    }
}

private final class LockedURLStore: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func snapshot() -> [URL] {
        lock.lock()
        let snapshot = urls
        lock.unlock()
        return snapshot
    }
}
