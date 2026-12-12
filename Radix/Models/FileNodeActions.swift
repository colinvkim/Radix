import Foundation

nonisolated enum FileNodeAction: CaseIterable, Equatable, Identifiable, Sendable {
    case quickLook
    case revealInFinder
    case open
    case openInTerminal
    case copyPath
    case moveToTrash

    var id: Self { self }

    var title: String {
        switch self {
        case .quickLook:
            return String(localized: "Quick Look", comment: "File action that previews the selected item.")
        case .revealInFinder:
            return String(localized: "Reveal in Finder", comment: "File action that shows the selected item in Finder.")
        case .open:
            return String(localized: "Open", comment: "File action that opens the selected item.")
        case .openInTerminal:
            return String(localized: "Open in Terminal", comment: "File action that opens a shell at the selected folder.")
        case .copyPath:
            return String(localized: "Copy Path", comment: "File action that copies the selected item's path.")
        case .moveToTrash:
            return String(localized: "Move to Trash", comment: "Destructive file action that moves the selected item to the Trash.")
        }
    }

    var systemImageName: String {
        switch self {
        case .quickLook:
            if #available(macOS 15.0, *) {
                return "document.viewfinder"
            }
            return "doc.viewfinder"
        case .revealInFinder:
            if #available(macOS 26.0, *) {
                return "finder"
            }
            return "folder"
        case .open:
            return "arrow.up.forward.app"
        case .openInTerminal:
            return "terminal"
        case .copyPath:
            if #available(macOS 15.0, *) {
                return "document.on.document"
            }
            return "doc.on.doc"
        case .moveToTrash:
            return "trash"
        }
    }

    func isEnabled(in availability: FileNodeActionAvailability) -> Bool {
        switch self {
        case .quickLook:
            return availability.canPreviewWithQuickLook
        case .revealInFinder:
            return availability.canRevealInFinder
        case .open, .openInTerminal:
            return availability.canOpen
        case .copyPath:
            return availability.canCopyPath
        case .moveToTrash:
            return availability.canMoveToTrash
        }
    }
}

nonisolated struct FileNodeActionAvailability: Equatable, Sendable {
    let canOpen: Bool
    let canPreviewWithQuickLook: Bool
    let canRevealInFinder: Bool
    let canCopyPath: Bool
    let canMoveToTrash: Bool
}

nonisolated extension FileNodeActionAvailability {
    init(
        node: FileNodeRecord?,
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy = .live(),
        snapshotSource: ScanSnapshotSource = .live,
        isReadOnlyMode: Bool = false
    ) {
        let supportsFileActions = node?.supportsFileActions == true
        let canUseLivePath = supportsFileActions && snapshotSource.allowsLivePathActions
        self.init(
            canOpen: canUseLivePath,
            canPreviewWithQuickLook: canUseLivePath,
            canRevealInFinder: canUseLivePath,
            canCopyPath: supportsFileActions && snapshotSource.allowsArchivedPathCopy,
            canMoveToTrash: !isReadOnlyMode && snapshotSource.allowsFileMutation
                && node?.supportsMoveToTrash(activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy) == true
        )
    }

    init(
        nodes: [FileNodeRecord],
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy = .live(),
        snapshotSource: ScanSnapshotSource = .live,
        isReadOnlyMode: Bool = false
    ) {
        guard nodes.count > 1 else {
            self.init(
                node: nodes.first,
                activeTarget: activeTarget,
                trashSafetyPolicy: trashSafetyPolicy,
                snapshotSource: snapshotSource,
                isReadOnlyMode: isReadOnlyMode
            )
            return
        }

        let supportsFileActions = nodes.allSatisfy(\.supportsFileActions)
        let canUseLivePaths = supportsFileActions && snapshotSource.allowsLivePathActions
        self.init(
            canOpen: false,
            canPreviewWithQuickLook: canUseLivePaths,
            canRevealInFinder: canUseLivePaths,
            canCopyPath: supportsFileActions && snapshotSource.allowsArchivedPathCopy,
            canMoveToTrash: supportsFileActions && !isReadOnlyMode && snapshotSource.allowsFileMutation
                && nodes.allSatisfy {
                    $0.supportsMoveToTrash(activeTarget: activeTarget, trashSafetyPolicy: trashSafetyPolicy)
                }
        )
    }
}

extension FileNodeRecord {
    nonisolated func supportsMoveToTrash(
        activeTarget: ScanTarget?,
        trashSafetyPolicy: TrashSafetyPolicy = .live()
    ) -> Bool {
        guard supportsFileActions, trashSafetyPolicy.blockReason(for: url) == nil else { return false }
        guard let activeTarget else { return true }
        return !(activeTarget.kind == .volume && activeTarget.id == id)
    }
}
