import SwiftUI

/// The treemap has no empty middle, so the open folder's size sits above it.
struct TreemapReadoutBar: View {
    let readout: DiskMapReadout

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(readout.size)
                .font(.title2.weight(.semibold))
                .monospacedDigit()

            if let detail = readout.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
            }

            if let status = readout.status ?? readout.coverage {
                Text(status)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(readout.accessibilityDescription)
    }
}
