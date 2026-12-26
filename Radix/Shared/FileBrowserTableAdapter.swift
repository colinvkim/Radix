import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct FileBrowserTableAdapter: NSViewRepresentable {
    let presentation: BrowserPresentation
    let controller: FileDragController
    let link: DiskMapLink
    let treeStore: FileTreeStore?
    /// A selection made in the map. The table scrolls to its row.
    let mapSelectionID: FileNodeRecord.ID?
    let onDragActiveChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(adapter: self) }

    func makeNSView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        view.attach = { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }
            coordinator?.attach(from: view)
        }
        return view
    }

    func updateNSView(_ view: AttachmentView, context: Context) {
        let previousSelectionID = context.coordinator.adapter.mapSelectionID
        context.coordinator.adapter = self
        if mapSelectionID != previousSelectionID { context.coordinator.unrevealedSelectionID = mapSelectionID }
        DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            view.attach?()
            coordinator?.updateLinkedRow()
        }
    }

    static func dismantleNSView(_ view: AttachmentView, coordinator: Coordinator) {
        view.attach = nil
        coordinator.detach()
    }

    final class AttachmentView: NSView {
        var attach: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.attach?() } }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator: NSObject, NSGestureRecognizerDelegate, NSDraggingSource {
        var adapter: FileBrowserTableAdapter
        /// A selection to scroll to once the table has its row. One that was made before the
        /// table appeared counts too, such as with Show in File Browser.
        var unrevealedSelectionID: FileNodeRecord.ID?
        private var laidOutContentContext: FileBrowserDisplayContext?
        private weak var table: NSTableView?
        private lazy var pan: NSPanGestureRecognizer = {
            let pan = NSPanGestureRecognizer(target: self, action: #selector(beginDrag(_:)))
            pan.delaysPrimaryMouseButtonEvents = true
            pan.delegate = self
            return pan
        }()
        private var press: (event: NSEvent, row: Int, context: FileBrowserDisplayContext)?
        private var session: FileDragSession?
        private let linkedRowHighlight = LinkedRowHighlightView()
        private var trackingArea: NSTrackingArea?
        private var observations: Set<AnyCancellable> = []

        init(adapter: FileBrowserTableAdapter) {
            self.adapter = adapter
            unrevealedSelectionID = adapter.mapSelectionID
            super.init()
        }

        func attach(from view: NSView) {
            if let table, table.window != nil {
                refreshRowHeights(in: table)
                return
            }
            var ancestor = view.superview
            while let container = ancestor {
                if let candidate = Self.table(in: container) {
                    if table !== candidate {
                        detach()
                        table = candidate
                        candidate.addGestureRecognizer(pan)
                        connect(to: candidate)
                    }
                    refreshRowHeights(in: candidate)
                    return
                }
                ancestor = container.superview
            }
        }

        private func refreshRowHeights(in table: NSTableView) {
            let contentContext = adapter.presentation.context
            guard laidOutContentContext != contentContext else { return }
            let visibleRows = table.rows(in: table.visibleRect)
            guard visibleRows.location != NSNotFound, visibleRows.length > 0 else { return }
            let end = min(NSMaxRange(visibleRows), table.numberOfRows)
            guard visibleRows.location < end else { return }
            laidOutContentContext = contentContext
            // A rescan can add a subtitle without changing the row's identity.
            // Invalidate after SwiftUI has updated the displayed cell contents.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: visibleRows.location..<end))
            }
        }

        private static func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfColumns > 1 {
                return table
            }
            for child in view.subviews {
                if let table = table(in: child) { return table }
            }
            return nil
        }

        func detach() {
            table?.removeGestureRecognizer(pan)
            disconnect()
            table = nil
            press = nil
            laidOutContentContext = nil
        }

        // MARK: Link with the disk map

        private func connect(to table: NSTableView) {
            let trackingArea = NSTrackingArea(
                rect: .zero,
                options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                owner: self
            )
            table.addTrackingArea(trackingArea)
            self.trackingArea = trackingArea

            adapter.link.mapHover
                .dropFirst()
                .sink { [weak self] _ in self?.updateLinkedRow() }
                .store(in: &observations)
            if let clipView = table.enclosingScrollView?.contentView {
                NotificationCenter.default
                    .publisher(for: NSView.boundsDidChangeNotification, object: clipView)
                    .sink { [weak self] _ in self?.updateListHoverAfterScrolling() }
                    .store(in: &observations)
            }
            updateLinkedRow()
        }

        private func disconnect() {
            observations.removeAll()
            if let trackingArea { table?.removeTrackingArea(trackingArea) }
            trackingArea = nil
            linkedRowHighlight.removeFromSuperview()
            adapter.link.setListHover(nil)
        }

        /// Marks the row that holds what the map points at. This moves one view behind the
        /// rows, so pointing around the map never updates the table itself.
        func updateLinkedRow() {
            guard let table else { return }
            if let id = unrevealedSelectionID, let row = adapter.presentation.row(for: id), row < table.numberOfRows {
                unrevealedSelectionID = nil
                table.scrollRowToVisible(row)
            }

            guard let row = row(holding: adapter.link.mapHover.value), row < table.numberOfRows else {
                linkedRowHighlight.removeFromSuperview()
                return
            }
            if linkedRowHighlight.superview !== table {
                table.addSubview(linkedRowHighlight, positioned: .below, relativeTo: nil)
            }
            linkedRowHighlight.frame = table.rect(ofRow: row).insetBy(dx: 10, dy: 0)
        }

        /// The row of an item, or of the closest folder in the table that contains it.
        private func row(holding nodeID: FileNodeRecord.ID?) -> Int? {
            var candidateID = nodeID
            while let id = candidateID {
                if let row = adapter.presentation.row(for: id) { return row }
                candidateID = adapter.treeStore?.parentID(of: id)
            }
            return nil
        }

        @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { updateListHover(at: event.locationInWindow) }
        @objc(mouseMoved:) func mouseMoved(with event: NSEvent) { updateListHover(at: event.locationInWindow) }
        @objc(mouseExited:) func mouseExited(with event: NSEvent) { adapter.link.setListHover(nil) }

        private func updateListHoverAfterScrolling() {
            guard adapter.link.listHover.value != nil, let window = table?.window else { return }
            updateListHover(at: window.mouseLocationOutsideOfEventStream)
        }

        private func updateListHover(at locationInWindow: NSPoint) {
            guard let table else { return }
            let point = table.convert(locationInWindow, from: nil)
            let row = table.visibleRect.contains(point) ? table.row(at: point) : -1
            let nodes = adapter.presentation.nodes
            adapter.link.setListHover(nodes.indices.contains(row) ? nodes[row].id : nil)
        }

        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldAttemptToRecognizeWith event: NSEvent
        ) -> Bool {
            guard event.type == .leftMouseDown, event.clickCount == 1,
                  !event.modifierFlags.contains(.control),
                  let table else { return false }
            let row = table.row(at: table.convert(event.locationInWindow, from: nil))
            let presentation = adapter.presentation
            guard presentation.nodes.indices.contains(row),
                  adapter.controller.canAttemptDrag(nodeID: presentation.nodes[row].id) else { return false }
            press = (event, row, presentation.context)
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: NSGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer
        ) -> Bool {
            guard let press, let table, other.view === table, other is NSPanGestureRecognizer else { return false }
            // Let the table extend a modified selection before the drag reads it.
            return !press.event.modifierFlags.isDisjoint(with: [.command, .shift])
                && !table.selectedRowIndexes.contains(press.row)
        }

        @objc private func beginDrag(_ pan: NSPanGestureRecognizer) {
            let presentation = adapter.presentation
            guard pan.state == .began, session == nil, let press, let table,
                  press.context == presentation.context,
                  presentation.nodes.indices.contains(press.row),
                  table.numberOfRows == presentation.nodes.count else { return }
            let selection = table.selectedRowIndexes
            let rows = selection.contains(press.row) ? selection : IndexSet(integer: press.row)
            let ids = rows.map { presentation.nodes[$0].id }
            guard let session = adapter.controller.prepare(nodeIDs: ids) else { return }
            if rows != selection {
                table.selectRowIndexes(rows, byExtendingSelection: false)
            }
            let visible = table.rows(in: table.visibleRect)
            var previewRows = IndexSet()
            let items = rows.compactMap { row -> NSDraggingItem? in
                guard let writer = session.pasteboardWriter(for: presentation.nodes[row].id) else { return nil }
                if NSLocationInRange(row, visible) { previewRows.insert(row) }
                return NSDraggingItem(pasteboardWriter: writer)
            }
            guard let firstItem = items.first else { return }

            var offset = NSPoint.zero
            let image: NSImage
            if previewRows.isEmpty {
                // A selected offscreen folder can own every visible selected descendant.
                image = NSWorkspace.shared.icon(for: session.nodes.first?.isDirectory == true ? .folder : .data)
            } else {
                image = table.dragImageForRows(
                    with: previewRows, tableColumns: Array(table.tableColumns.prefix(1)), event: press.event, offset: &offset
                )
            }
            let point = table.convert(press.event.locationInWindow, from: nil)
            let frame = NSRect(
                x: point.x - image.size.width / 2 + offset.x,
                y: point.y - image.size.height / 2 + offset.y,
                width: image.size.width,
                height: image.size.height
            )
            firstItem.setDraggingFrame(frame, contents: image)
            for item in items.dropFirst() { item.setDraggingFrame(frame, contents: nil) }

            self.session = session
            session.begin()
            adapter.onDragActiveChange(session.canCollect)
            if #available(macOS 27, *) {
                if table.beginDraggingSession(items: items, gesture: pan, source: self) == nil {
                    session.end(operation: [])
                    self.session = nil
                    adapter.onDragActiveChange(false)
                }
            } else {
                table.beginDraggingSession(with: items, event: press.event, source: self)
            }
        }

        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            self.session?.operationMask(for: context) ?? []
        }

        func draggingSession(
            _ draggingSession: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            let completed = session
            session = nil
            adapter.onDragActiveChange(false)
            completed?.end(at: screenPoint, operation: operation)
        }
    }
}

private final class LinkedRowHighlightView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        autoresizingMask = [.width]
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = min(bounds.height / 2, 8)
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
