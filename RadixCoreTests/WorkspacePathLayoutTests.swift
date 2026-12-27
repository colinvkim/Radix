import Testing
@testable import RadixCore

struct WorkspacePathLayoutTests {
    @Test func deepPathsCollapseFromTheMiddleAndKeepTheScannedFolderLongest() {
        #expect(WorkspacePathLayout.collapsedAncestors(count: 4) == [0..<0, 1..<2, 1..<3, 1..<4, 0..<4])
    }

    @Test func theScannedFolderAloneHasNothingToCollapse() {
        #expect(WorkspacePathLayout.collapsedAncestors(count: 0) == [0..<0])
    }

    /// Every range is laid out until one fits, so their number has to stay small.
    @Test func veryDeepPathsOnlyTryToShowAFewFolders() {
        let ranges = WorkspacePathLayout.collapsedAncestors(count: 100, maximumShown: 3)
        #expect(ranges == [1..<98, 1..<99, 1..<100, 0..<100])
        #expect(WorkspacePathLayout.collapsedAncestors(count: 3, maximumShown: 3).first == 0..<0)
    }
}
