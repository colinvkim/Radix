import SwiftUI

/// Shows the progress of reading and writing snapshots, and where a snapshot was saved.
/// Progress changes often, so only this view follows it.
struct SnapshotBanners: View {
    let workflow: ArchiveWorkflowCoordinator
    let snapshots: SnapshotModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            if let operation = workflow.operation {
                ArchiveOperationBanner(operation: operation, onCancel: { workflow.cancel() })
                    .topBannerTransition()
            } else if let confirmation = snapshots.exportConfirmation {
                ExportConfirmationBanner(
                    title: confirmation.title,
                    onReveal: { snapshots.revealExportedSnapshotInFinder() },
                    onDismiss: { snapshots.dismissExportConfirmation() }
                )
                .topBannerTransition()
            }
        }
        .padding(.top, 12)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(TopBannerPresentation.animation(reduceMotion: reduceMotion), value: workflow.operation?.id)
        .animation(TopBannerPresentation.animation(reduceMotion: reduceMotion), value: snapshots.exportConfirmation?.id)
    }
}

private struct ArchiveOperationBanner: View {
    let operation: ArchiveOperationState
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            progressView

            VStack(alignment: .leading, spacing: 2) {
                Text(operation.title)
                    .font(.subheadline.weight(.semibold))
                messageText
            }
            .lineLimit(1)
            .frame(width: 280, alignment: .leading)

            Button {
                onCancel()
            } label: {
                Label("Cancel", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Cancel")
        }
        .topBannerSurface()
    }

    private var messageText: some View {
        Text(operation.message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .overlay {
                if !reduceMotion {
                    ShimmeringTextHighlight(
                        text: operation.message,
                        font: .caption
                    )
                }
            }
    }

    @ViewBuilder
    private var progressView: some View {
        if let progressFraction = operation.progressFraction {
            ProgressView(value: progressFraction, total: 1)
                .frame(width: 96)
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }
}

private struct ExportConfirmationBanner: View {
    let title: String
    let onReveal: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)

            Text(title)
                .font(.subheadline.weight(.semibold))

            Button("Show in Finder") {
                onReveal()
            }
            .buttonStyle(.borderless)

            Button {
                onDismiss()
            } label: {
                Label("Dismiss", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
        }
        .topBannerSurface()
    }
}
