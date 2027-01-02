import SwiftUI

/// The map of a scan that can be compared, or a placeholder until it was read.
struct ScanComparisonPreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let overview: ScanMapOverview?
    let style: ScanMapOverviewStyle
    let size: CGFloat

    var body: some View {
        ZStack {
            if let overview {
                ScanOverviewMap(overview: overview, style: style)
                    .transition(.opacity)
            } else {
                ScanOverviewMap.Placeholder()
                    .transition(.opacity)
            }
        }
        // A popover makes anything flexible smaller before it grows.
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: overview)
    }
}

/// The icon and title shown when there is nothing to compare. They are closer together than in a
/// label, whose spacing is for a whole window.
struct ScanComparisonEmptyTitle: View {
    let title: Text

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            title
                .bold()
        }
    }
}

/// Why a file wasn't added, or what to know about the two scans.
struct ScanComparisonSetupNote: View {
    let setup: ScanComparisonSetup
    let earlier: ScanComparisonCandidate?

    var body: some View {
        if let message = setup.errorMessage {
            note(message, systemImage: "exclamationmark.triangle.fill", style: .orange)
        } else if let message = setup.settingsNote(for: earlier) {
            note(message, systemImage: "info.circle", style: .secondary)
        }
    }

    private func note(_ message: String, systemImage: String, style: some ShapeStyle) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(style)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Reads the maps of snapshots that were saved without one. That reads a whole file, so it
    /// isn't done for a scan that the pointer only passes, or while no maps show.
    func loadsComparisonOverviews(
        earlier: ScanComparisonCandidate?, later: ScanComparisonCandidate?,
        using load: @escaping (ScanComparisonCandidate.ID) async -> Void
    ) -> some View {
        let missing = earlier == nil ? [] : [earlier, later].compactMap { $0 }.filter { $0.overview == nil }.map(\.id)
        return task(id: missing) {
            guard !missing.isEmpty, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            for id in missing where !Task.isCancelled { await load(id) }
        }
    }
}
