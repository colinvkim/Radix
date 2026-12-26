import Testing
@testable import RadixCore

struct WorkspacePathLayoutTests {
    @Test func deepPathsCollapseFromTheMiddleAndKeepTheScannedFolderLongest() {
        #expect(WorkspacePathLayout.collapsedAncestors(count: 4) == [0..<0, 1..<2, 1..<3, 1..<4, 0..<4])
    }

    @Test func theScannedFolderAloneHasNothingToCollapse() {
        #expect(WorkspacePathLayout.collapsedAncestors(count: 0) == [0..<0])
    }
}
