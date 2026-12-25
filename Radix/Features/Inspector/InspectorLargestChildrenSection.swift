import SwiftUI

struct InspectorLargestChildrenSection: View, Equatable {
    let children: [FileNodeRecord]
    let selectChild: (FileNodeRecord) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.children == rhs.children }

    var body: some View {
        Section("Largest Children") {
            // Showing another node in an existing row costs far less than making a new row.
            ForEach(children.indices, id: \.self) { index in
                InspectorLargestChildButton(node: children[index], select: selectChild)
                    .equatable()
            }
        }
    }
}

private struct InspectorLargestChildButton: View, Equatable {
    let node: FileNodeRecord
    let select: (FileNodeRecord) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.node == rhs.node }

    @State private var isHovering = false

    var body: some View {
        Button {
            select(node)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: node.systemImageName)
                    .foregroundStyle(node.isDirectory ? Color.accentColor : Color.secondary)
                    .frame(width: 18)

                Text(node.displayName)
                    .lineLimit(1)

                Spacer()

                Text(RadixFormatters.size(node.allocatedSize))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .background {
                if isHovering {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.08))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
