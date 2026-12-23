import Foundation

@MainActor
final class HostNotesStore: ObservableObject {
    @Published private var notesByHost: [String: String] {
        didSet { save() }
    }

    private let defaultsKey = "porter.hostNotes"

    init() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            notesByHost = [:]
            return
        }
        notesByHost = decoded
    }

    func note(for hostAlias: String) -> String {
        notesByHost[hostAlias, default: ""]
    }

    func setNote(_ note: String, for hostAlias: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            notesByHost.removeValue(forKey: hostAlias)
        } else {
            notesByHost[hostAlias] = note
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notesByHost) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
