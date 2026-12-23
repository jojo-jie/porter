import Foundation

/// Selection is scoped to a directory and ordered by the currently visible rows.
struct RemoteDirectorySelection: Equatable {
    private(set) var names: Set<String> = []
    private(set) var anchor: String?

    mutating func select(_ name: String, orderedNames: [String], command: Bool = false, shift: Bool = false) {
        if name == ".." {
            names = [name]
            anchor = name
            return
        }
        if shift, let anchor, let start = orderedNames.firstIndex(of: anchor), let end = orderedNames.firstIndex(of: name) {
            let range = Set(orderedNames[min(start, end)...max(start, end)].filter { $0 != ".." })
            names = command ? names.union(range) : range
        } else if command {
            if !names.insert(name).inserted { names.remove(name) }
            anchor = name
        } else {
            names = [name]
            anchor = name
        }
        if name != ".." { names.remove("..") }
    }

    mutating func retain(_ visibleNames: Set<String>) {
        names.formIntersection(visibleNames)
        if let anchor, !visibleNames.contains(anchor) { self.anchor = nil }
    }

    mutating func replace(_ old: String, with new: String?) {
        if names.remove(old) != nil, let new { names.insert(new) }
        if anchor == old { anchor = new }
    }
}
