import Testing
@testable import PorterApp

struct RemoteDirectorySelectionTests {
    private let rows = ["..", "a", "b", "c", "d"]

    @Test func commandTogglesWithoutLosingOtherItems() {
        var selection = RemoteDirectorySelection()
        selection.select("a", orderedNames: rows)
        selection.select("c", orderedNames: rows, command: true)
        #expect(selection.names == ["a", "c"])
        selection.select("a", orderedNames: rows, command: true)
        #expect(selection.names == ["c"])
    }

    @Test func shiftUsesVisibleOrderAndKeepsAnchor() {
        var selection = RemoteDirectorySelection()
        selection.select("d", orderedNames: rows)
        selection.select("b", orderedNames: rows, shift: true)
        #expect(selection.names == ["b", "c", "d"])
        #expect(selection.anchor == "d")
        selection.select("c", orderedNames: rows, shift: true)
        #expect(selection.names == ["c", "d"])
    }

    @Test func commandShiftAddsRangeAndFilterDropsHiddenSelection() {
        var selection = RemoteDirectorySelection()
        selection.select("a", orderedNames: rows)
        selection.select("c", orderedNames: rows, command: true)
        selection.select("d", orderedNames: rows, command: true, shift: true)
        #expect(selection.names == ["a", "c", "d"])
        selection.retain(["..", "a", "d"])
        #expect(selection.names == ["a", "d"])
        #expect(selection.anchor == nil)
        selection.select("d", orderedNames: ["..", "a", "d"], shift: true)
        #expect(selection.names == ["d"])
    }

    @Test func parentNeverJoinsDownloadSelection() {
        var selection = RemoteDirectorySelection()
        selection.select("a", orderedNames: rows)
        selection.select("..", orderedNames: rows, command: true)
        #expect(selection.names == [".."])
        selection.select("b", orderedNames: rows, shift: true)
        #expect(selection.names == ["a", "b"])
    }

    @Test func renameAndDeletePreserveOtherSelectedFiles() {
        var selection = RemoteDirectorySelection()
        selection.select("a", orderedNames: rows)
        selection.select("b", orderedNames: rows, command: true)
        selection.replace("b", with: "renamed")
        #expect(selection.names == ["a", "renamed"])
        selection.replace("a", with: nil)
        #expect(selection.names == ["renamed"])
    }

    @Test func editingScopeCoversDescendantsButNotSiblingsOrOtherConnections() {
        #expect(RemoteFileEditCoordinator.isSameOrDescendantSessionKey("connection-a|/dir/file", of: "connection-a|/dir"))
        #expect(RemoteFileEditCoordinator.isSameOrDescendantSessionKey("connection-a|/dir", of: "connection-a|/dir"))
        #expect(RemoteFileEditCoordinator.isSameOrDescendantSessionKey("connection-a|/dir/file", of: "connection-a|/"))
        #expect(!RemoteFileEditCoordinator.isSameOrDescendantSessionKey("connection-a|/directory/file", of: "connection-a|/dir"))
        #expect(!RemoteFileEditCoordinator.isSameOrDescendantSessionKey("connection-b|/dir/file", of: "connection-a|/dir"))
    }
}
