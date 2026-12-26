import SwiftUI

enum WorkspaceFocusTarget: Hashable {
    case chart
    case contents
}

/// Whether the file list is open below the map.
enum WorkspaceContentsVisibility {
    static func title(isShown: Bool) -> String {
        isShown
            ? String(localized: "Hide Contents", comment: "Action that closes the file list below the disk map.")
            : String(localized: "Show Contents", comment: "Action that opens the file list below the disk map.")
    }

    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.28)
    }
}

enum ChartViewportAction {
    case zoomIn
    case zoomOut
    case reset
}

private struct FileListFilterActionKey: FocusedValueKey {
    typealias Value = (FileBrowserFindTarget) -> Void
}

private struct ChartViewportActionKey: FocusedValueKey {
    typealias Value = (ChartViewportAction) -> Void
}

extension FocusedValues {
    @Entry var isDiscardPileUndoContext: Bool?
    @Entry var isWorkspaceWindowFocused: Bool?
    @Entry var isFileListSearchFieldFocused: Bool?
    @Entry var showsContents: Binding<Bool>?

    var fileListFilterAction: ((FileBrowserFindTarget) -> Void)? {
        get { self[FileListFilterActionKey.self] }
        set { self[FileListFilterActionKey.self] = newValue }
    }

    var chartViewportAction: ((ChartViewportAction) -> Void)? {
        get { self[ChartViewportActionKey.self] }
        set { self[ChartViewportActionKey.self] = newValue }
    }
}
