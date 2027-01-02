import SwiftUI

/// The earlier scans to choose from.
struct ScanComparisonPickerList: View {
    struct Row: Identifiable {
        let id: ScanComparisonCandidate.ID
        let date: String
        let age: String
        let change: String
        let fileURL: URL?
        /// The scan on screen always stays.
        let canRemove: Bool
    }

    let rows: [Row]
    /// The rows line up as if each date were as wide as this one.
    let widestDate: String
    let highlightedID: Row.ID?
    /// Only for the keyboard: the pointer is already where the highlight is.
    let scrollsToHighlight: Bool
    let actions: ScanComparisonPickerActions
    let pointAt: (Row.ID) -> Void

    private static let visibleRowCount = 6.5

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        rowButton(row)
                            .id(row.id)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(height: ScanComparisonPickerRowStyle.height * min(CGFloat(rows.count), Self.visibleRowCount))
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: highlightedID) { _, id in
                if scrollsToHighlight, let id { proxy.scrollTo(id) }
            }
        }
    }

    private func rowButton(_ row: Row) -> some View {
        let isHighlighted = row.id == highlightedID
        let secondary = isHighlighted
            ? AnyShapeStyle(ScanComparisonPickerRowStyle.highlightedText.opacity(0.85))
            : AnyShapeStyle(.secondary)

        return Button { actions.compare(row.id) } label: {
            HStack(spacing: 8) {
                Text(widestDate)
                    .hidden()
                    .overlay(alignment: .leading) { Text(row.date).fixedSize() }

                Text(row.age)
                    .foregroundStyle(secondary)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 4)

                Text(row.change)
                    .foregroundStyle(secondary)
                    .fixedSize()
            }
            .monospacedDigit()
        }
        .buttonStyle(ScanComparisonPickerRowStyle(isHighlighted: isHighlighted))
        .help(row.fileURL?.path ?? "")
        .onHover { if $0 { pointAt(row.id) } }
        .contextMenu {
            Button(FileNodeAction.revealInFinder.title, systemImage: FileNodeAction.revealInFinder.systemImageName) {
                actions.revealInFinder(row.id)
            }
            .disabled(row.fileURL == nil)
            if row.canRemove {
                Button("Remove from List", systemImage: "minus.circle") { actions.remove(row.id) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }
}

/// A row that highlights as in a menu. The picker moves the highlight, so that the pointer and the
/// arrow keys share one.
struct ScanComparisonPickerRowStyle: ButtonStyle {
    static let height: CGFloat = 30
    static let highlightedText = Color(nsColor: .alternateSelectedControlTextColor)

    let isHighlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
            .contentShape(Rectangle())
            .foregroundStyle(isHighlighted ? AnyShapeStyle(Self.highlightedText) : AnyShapeStyle(.primary))
            .background(
                isHighlighted ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }
}
