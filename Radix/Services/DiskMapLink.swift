import Combine
import Foundation

/// The colors the disk map drew, by item. The list of contents uses them as its legend.
nonisolated struct DiskMapLegend: Equatable, Sendable {
    let mode: ScanVisualizationMode
    private let tokenByNodeID: [FileNodeRecord.ID: SunburstColorToken]
    private let layoutID: String?

    static let empty = DiskMapLegend(mode: .sunburst, tokenByNodeID: [:], layoutID: nil)

    static func sunburst(_ segments: [SunburstSegment], layoutID: String?) -> DiskMapLegend {
        DiskMapLegend(
            mode: .sunburst,
            tokenByNodeID: tokens(segments.lazy.map { ($0.nodeID, $0.colorToken) }),
            layoutID: layoutID
        )
    }

    static func treemap(_ segments: [TreemapSegment], layoutID: String?) -> DiskMapLegend {
        DiskMapLegend(
            mode: .treemap,
            tokenByNodeID: tokens(segments.lazy.map { ($0.nodeID, $0.colorToken) }),
            layoutID: layoutID
        )
    }

    /// `nil` for an item the map doesn't draw on its own.
    func token(for nodeID: FileNodeRecord.ID) -> SunburstColorToken? {
        tokenByNodeID[nodeID]
    }

    static func == (lhs: DiskMapLegend, rhs: DiskMapLegend) -> Bool {
        lhs.mode == rhs.mode && lhs.layoutID == rhs.layoutID
    }

    private static func tokens(
        _ entries: some Sequence<(String?, SunburstColorToken)>
    ) -> [FileNodeRecord.ID: SunburstColorToken] {
        entries.reduce(into: [:]) { tokens, entry in
            if let nodeID = entry.0 { tokens[nodeID] = entry.1 }
        }
    }
}

/// Ties the disk map and the list of contents together.
///
/// Only `legend` is published, and it changes once per map layout. Hovering changes far
/// more often, so it travels through subjects that each side applies to its highlight
/// alone, without updating the table's rows or redrawing the map.
@MainActor
final class DiskMapLink: ObservableObject {
    @Published private(set) var legend = DiskMapLegend.empty

    /// The item under the pointer in the map.
    let mapHover = CurrentValueSubject<FileNodeRecord.ID?, Never>(nil)
    /// The item under the pointer in the list.
    let listHover = CurrentValueSubject<FileNodeRecord.ID?, Never>(nil)

    func updateLegend(_ nextLegend: DiskMapLegend) {
        guard legend != nextLegend else { return }
        legend = nextLegend
    }

    func setMapHover(_ nodeID: FileNodeRecord.ID?) {
        guard mapHover.value != nodeID else { return }
        mapHover.send(nodeID)
    }

    func setListHover(_ nodeID: FileNodeRecord.ID?) {
        guard listHover.value != nodeID else { return }
        listHover.send(nodeID)
    }
}
