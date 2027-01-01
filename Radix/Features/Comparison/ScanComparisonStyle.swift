import SwiftUI

extension ScanComparisonSide {
    func color(in colorScheme: ColorScheme) -> Color {
        ScanComparisonColorResolver.color(of: self, appearance: colorScheme == .dark ? .dark : .light)
    }
}

extension ScanComparisonItem {
    /// The side that had more of the change. Nil when neither did, as for most moved items.
    var mainSide: ScanComparisonSide? {
        if allocatedDelta == 0 { return increasedAllocatedSize > 0 ? .added : nil }
        return allocatedDelta > 0 ? .added : .freed
    }

    var systemImageName: String {
        displayNode?.systemImageName ?? (isDirectory ? "folder.fill" : "doc.fill")
    }
}

/// The colored mark of a side, as in the map.
struct ScanComparisonSwatch: View {
    @Environment(\.colorScheme) private var colorScheme

    let side: ScanComparisonSide
    var size: CGFloat = 9

    var body: some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(side.color(in: colorScheme))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// How much was freed and added, as two parts of one bar.
struct ScanComparisonBalanceBar: View {
    @Environment(\.colorScheme) private var colorScheme

    let freed: Int64
    let added: Int64

    var body: some View {
        GeometryReader { geometry in
            let total = Double(freed) + Double(added)
            let width = max(geometry.size.width - 2, 0)
            let freedWidth = total > 0 ? width * Double(freed) / total : 0
            HStack(spacing: 2) {
                if freed > 0 {
                    bar(.freed).frame(width: added > 0 ? min(max(freedWidth, 2), width - 2) : nil)
                }
                if added > 0 { bar(.added) }
            }
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }

    private func bar(_ side: ScanComparisonSide) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(side.color(in: colorScheme))
    }
}
