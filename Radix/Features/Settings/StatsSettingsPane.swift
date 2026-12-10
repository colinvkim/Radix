import SwiftUI

struct StatsSettingsPane: View {
    private static let emptyValueText = "—"

    @State private var scanPanelSource = WindowAnchor.Source()
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        Form {
            if appModel.usageStats.totalScansRun == 0 {
                StatsEmptyState(scanState: appModel.scanState) {
                    appModel.presentScanPanel(.folder, from: scanPanelSource.window)
                }
            } else {
                Section {
                    SpaceExploredHero(
                        bytes: appModel.usageStats.totalBytesScanned,
                        emptyValueText: Self.emptyValueText
                    )
                }

                Section("Scanning") {
                    StatValueRow(
                        String(
                            localized: "Scans run",
                            comment: "Stats pane label for the total number of scans run."
                        ),
                        value: countText(appModel.usageStats.totalScansRun)
                    )
                    StatValueRow(
                        String(
                            localized: "Largest scan",
                            comment: "Stats pane label for the largest scan by size."
                        ),
                        value: sizeText(appModel.usageStats.largestScanBytes)
                    )
                    StatValueRow(
                        String(
                            localized: "Average scan speed",
                            comment: "Stats pane label for the average scan throughput."
                        ),
                        value: rateText(appModel.usageStats.averageScanBytesPerSecond)
                    )
                    StatValueRow(
                        String(
                            localized: "Fastest scan speed",
                            comment: "Stats pane label for the fastest scan throughput."
                        ),
                        value: rateText(appModel.usageStats.fastestScanBytesPerSecond)
                    )
                }

                Section("Interaction") {
                    StatValueRow(
                        String(
                            localized: "Sunburst segments clicked",
                            comment: "Stats pane label for how often sunburst segments were clicked."
                        ),
                        value: countText(appModel.usageStats.sunburstSegmentsClicked)
                    )
                }

                Section("Trash") {
                    StatValueRow(
                        String(
                            localized: "Files moved to Trash",
                            comment: "Stats pane label for the number of files moved to Trash."
                        ),
                        value: countText(appModel.usageStats.filesDeleted)
                    )
                    StatValueRow(
                        String(
                            localized: "Folders moved to Trash",
                            comment: "Stats pane label for the number of folders moved to Trash."
                        ),
                        value: countText(appModel.usageStats.foldersDeleted)
                    )
                    StatValueRow(
                        String(
                            localized: "Bytes moved to Trash",
                            comment: "Stats pane label for the total bytes moved to Trash."
                        ),
                        value: sizeText(appModel.usageStats.bytesMovedToTrash)
                    )
                    StatValueRow(
                        String(
                            localized: "Largest trash move",
                            comment: "Stats pane label for the largest single move to Trash."
                        ),
                        value: sizeText(appModel.usageStats.largestTrashMoveBytes)
                    )
                }
            }
        }
        .formStyle(.grouped)
        .background { WindowAnchor(source: scanPanelSource).frame(width: 0, height: 0) }
    }

    private func countText(_ value: Int) -> String {
        guard value > 0 else { return Self.emptyValueText }
        return value.formatted()
    }

    private func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return Self.emptyValueText }
        return RadixFormatters.size(bytes)
    }

    private func rateText(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else {
            return Self.emptyValueText
        }

        let size = RadixFormatters.size(Int64(bytesPerSecond.rounded()))
        return String(localized: "\(size)/s", comment: "Scan speed. The argument is a formatted data size, such as 42 MB.")
    }
}

private struct StatsEmptyState: View {
    @ObservedObject var scanState: ScanCoordinator
    let startScan: () -> Void

    var body: some View {
        let isScanning = scanState.isForegroundScanOperationInProgress

        Section {
            VStack(spacing: 12) {
                Group {
                    if isScanning {
                        ProgressView()
                            .controlSize(.large)
                    } else {
                        Image(systemName: "chart.bar.doc.horizontal")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(spacing: 4) {
                    (isScanning ? Text("Scan in progress") : Text("No Stats Yet"))
                        .font(.headline)

                    (isScanning
                        ? Text("Stats will appear when your first scan finishes.")
                        : Text("Run your first scan to start building local usage stats."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if !isScanning {
                    Button("Start First Scan", action: startScan)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }
}

private struct SpaceExploredHero: View {
    let bytes: Int64
    let emptyValueText: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayedBytes = 0.0

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "sparkles")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 4) {
                Text("Space explored")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                CountingSizeText(bytes: displayedBytes, emptyValueText: emptyValueText)
                    .font(.largeTitle.weight(.semibold))
                    .monospacedDigit()
                    .accessibilityLabel("Space explored")
                    .accessibilityValue(bytes > 0 ? RadixFormatters.size(bytes) : emptyValueText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .task(id: bytes) {
            withAnimation(reduceMotion ? nil : .timingCurve(0.33, 1, 0.68, 1, duration: 0.65)) {
                displayedBytes = Double(max(0, bytes))
            }
        }
    }
}

private struct CountingSizeText: View, Animatable {
    var bytes: Double
    let emptyValueText: String

    var animatableData: Double {
        get { bytes }
        set { bytes = newValue }
    }

    var body: some View {
        let roundedBytes = Int64(bytes.rounded())
        Text(roundedBytes > 0 ? RadixFormatters.size(roundedBytes) : emptyValueText)
    }
}

private struct StatValueRow: View {
    private let title: String
    private let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        LabeledContent(title) {
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}
