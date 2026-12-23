import Testing
@testable import PorterApp

struct RemoteSearchParsingTests {
    @Test func preservesWhitespaceAndShellCharactersInPaths() {
        let output = "./ leading.txt\n./trailing.txt \n./ spaced directory /'quoted' $file*.txt\n./tab\t\n"
        let paths = RemoteSearchService.parseSearchOutput(output).map(\.path)
        #expect(paths == [" leading.txt", "trailing.txt ", " spaced directory /'quoted' $file*.txt", "tab\t"])
    }

    @Test func ignoresEmptyLinesAndOnlyRemovesRelativePrefix() {
        let paths = RemoteSearchService.parseSearchOutput("\n./folder/file\n../other\n").map(\.path)
        #expect(paths == ["folder/file", "../other"])
    }
}
