import Foundation

/// A class, because views compare what they are given, and thousands of nodes take long.
nonisolated final class InspectorSelectionSummary: Sendable {
    let selectedNodes: [FileNodeRecord]
    let topLevelSelectedNodes: [FileNodeRecord]
    let allocatedSize: Int64
    let containsOverlappingSelections: Bool
    let missingSelectedNodeCount: Int
    let selectedFolderCount: Int
    let selectedPackageCount: Int
    let selectedFileCount: Int
    let selectedStorageCategoryCount: Int
    let containsSharedStorageItems: Bool
    let containsKnownClones: Bool
    private let isInDisplayOrder: Bool

    init(selection: FileTreeNodeSelection, fileTreeStore: FileTreeStore?) {
        selectedNodes = selection.nodes
        isInDisplayOrder = selection.isInDisplayOrder

        var selectedFolderCount = 0
        var selectedPackageCount = 0
        var selectedFileCount = 0
        var selectedStorageCategoryCount = 0
        var containsSharedStorageItems = false
        var containsKnownClones = false

        for node in selectedNodes {
            if node.isSynthetic {
                selectedStorageCategoryCount += 1
            } else if node.isPackage {
                selectedPackageCount += 1
            } else if node.isDirectory {
                selectedFolderCount += 1
            } else {
                selectedFileCount += 1
            }

            if node.cloneIdentity != nil {
                containsKnownClones = true
                containsSharedStorageItems = true
            } else if node.mayShareDataBlocks {
                containsSharedStorageItems = true
            }
        }

        if let fileTreeStore {
            let (presentCount, topLevelOffsets) = fileTreeStore.presence(of: selection)
            topLevelSelectedNodes = topLevelOffsets.count == selectedNodes.count
                ? selectedNodes
                : topLevelOffsets.map { selection.nodes[$0] }
            containsOverlappingSelections = topLevelOffsets.count != presentCount
            missingSelectedNodeCount = selectedNodes.count - presentCount
        } else {
            topLevelSelectedNodes = selectedNodes
            containsOverlappingSelections = false
            missingSelectedNodeCount = 0
        }

        allocatedSize = topLevelSelectedNodes.reduce(0) {
            ScanIntegerMath.addingClamped($0, $1.allocatedSize)
        }
        self.selectedFolderCount = selectedFolderCount
        self.selectedPackageCount = selectedPackageCount
        self.selectedFileCount = selectedFileCount
        self.selectedStorageCategoryCount = selectedStorageCategoryCount
        self.containsSharedStorageItems = containsSharedStorageItems
        self.containsKnownClones = containsKnownClones
    }

    var selectedCount: Int {
        selectedNodes.count
    }

    var topLevelSelectedCount: Int {
        topLevelSelectedNodes.count
    }

    var selectedNodesByAllocatedSize: [FileNodeRecord] {
        selectedNodes.sorted(by: Self.isOrderedBefore)
    }

    func largestSelectedNodes(limit: Int) -> [FileNodeRecord] {
        guard limit > 0 else { return [] }
        if isInDisplayOrder { return Array(selectedNodes.prefix(limit)) }
        guard selectedNodes.count > limit else {
            return selectedNodesByAllocatedSize
        }

        var largest: [FileNodeRecord] = []
        largest.reserveCapacity(limit)
        for node in selectedNodes {
            if largest.count == limit, !Self.isOrderedBefore(node, largest[limit - 1]) { continue }
            let insertionIndex = largest.firstIndex { existing in
                Self.isOrderedBefore(node, existing)
            } ?? largest.endIndex
            largest.insert(node, at: insertionIndex)
            if largest.count > limit {
                largest.removeLast()
            }
        }
        return largest
    }

    private static func isOrderedBefore(_ lhs: FileNodeRecord, _ rhs: FileNodeRecord) -> Bool {
        if lhs.allocatedSize != rhs.allocatedSize {
            return lhs.allocatedSize > rhs.allocatedSize
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
