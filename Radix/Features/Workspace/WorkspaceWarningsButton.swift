import SwiftUI

/// Says that part of the scan couldn't be read, so sizes may be too low. Only present when
/// that happened, and quiet when macOS is only protecting its own files.
struct WorkspaceWarningsButton: View {
    let snapshot: ScanSnapshot
    let fullDiskAccessStatus: FullDiskAccessStatus
    let openFullDiskAccessSettings: () -> Void

    @State private var showsWarnings = false

    var body: some View {
        let presentation = ScanWarningPresentation(
            selectionName: snapshot.target.displayName,
            warnings: snapshot.scanWarnings,
            fullDiskAccessAdvice: PermissionAdvisor.fullDiskAccessAdvice(
                for: snapshot.scanWarnings,
                fullDiskAccessStatus: fullDiskAccessStatus,
                snapshotSource: snapshot.source
            )
        )

        let isExpected = presentation.kind == .expectedMacOSProtection

        Button {
            showsWarnings = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isExpected ? "lock.shield" : "exclamationmark.triangle.fill")
                    .imageScale(.small)
                Text(isExpected
                    ? "^[\(presentation.warnings.count) protected location](inflect: true)"
                    : "^[\(presentation.warnings.count) warning](inflect: true)")
            }
            .foregroundStyle(isExpected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(presentation.showWarningsTitle)
        .help(presentation.reviewSummary)
        .onChange(of: snapshot.id) { _, _ in
            showsWarnings = false
        }
        .popover(isPresented: $showsWarnings, arrowEdge: .bottom) {
            ScanWarningsPopover(
                presentation: presentation,
                openFullDiskAccessSettings: openFullDiskAccessSettings
            )
            // The button sits in the one-line title.
            .lineLimit(nil)
        }
    }
}
