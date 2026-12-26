import SwiftUI

/// The words in the middle of the sunburst. Every line has a fixed place for a
/// given diameter, so moving between items changes text and never the layout.
struct SunburstReadoutView: View, Equatable {
    /// Below this, the middle only has room for the folder, and other items
    /// are named in the corner of the map instead.
    static let minimumDiameterForItems: CGFloat = 92

    let readout: DiskMapReadout
    let diameter: CGFloat
    /// Pointing at the middle offers the way up in place of the words.
    let showsUpArrow: Bool

    var body: some View {
        let metrics = Metrics(diameter: diameter)

        MapUpArrowSwap(showsUpArrow: showsUpArrow) {
            lines(metrics)
        } arrow: {
            ZStack {
                Circle()
                    .fill(.quaternary)
                    .opacity(0.7)

                Image(systemName: "chevron.up")
                    .font(.system(size: diameter * 0.2, weight: .semibold))
            }
        }
        .frame(width: diameter, height: diameter)
        // While the map resizes, only the center point moves: the lines keep
        // their places relative to each other and to it.
        .transaction { $0.animation = nil }
        .frame(width: 0, height: 0)
        .geometryGroup()
    }

    private func lines(_ metrics: Metrics) -> some View {
        ZStack {
            if metrics.titleLines > 0 {
                Text(readout.title)
                    .font(.system(size: metrics.titleSize, weight: .semibold))
                    .lineLimit(metrics.titleLines)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .frame(
                        width: metrics.titleWidth,
                        height: metrics.titleHeight,
                        alignment: .bottom
                    )
                    .offset(y: metrics.titleOffset)
            }

            Text(readout.size)
                .font(.system(size: metrics.sizeSize, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: metrics.sizeWidth, height: metrics.sizeHeight)

            if metrics.captionLines > 0, let caption = caption(lineCount: metrics.captionLines) {
                Text(caption)
                    .font(.system(size: metrics.captionSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(metrics.captionLines)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
                    .frame(
                        width: metrics.captionWidth,
                        height: metrics.captionHeight,
                        alignment: .top
                    )
                    .offset(y: metrics.captionOffset)
            }
        }
    }

    private func caption(lineCount: Int) -> String? {
        let lines = [readout.detail, readout.status].compactMap(\.self)
        return lineCount > 1 ? lines.joined(separator: "\n") : lines.last
    }
}

private extension SunburstReadoutView {
    /// Line sizes and positions for one diameter. Widths follow the circle:
    /// the farther a line sits from the middle, the less room it has.
    struct Metrics {
        let titleSize: CGFloat
        let titleLines: Int
        let sizeSize: CGFloat
        let captionSize: CGFloat
        let captionLines: Int

        let titleHeight: CGFloat
        let titleWidth: CGFloat
        let titleOffset: CGFloat
        let sizeHeight: CGFloat
        let sizeWidth: CGFloat
        let captionHeight: CGFloat
        let captionWidth: CGFloat
        let captionOffset: CGFloat

        init(diameter: CGFloat) {
            switch diameter {
            case 196...:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (14, 2, 36, 12, 2)
            case 150..<196:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (13, 1, 28, 11, 2)
            case 120..<150:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (12, 1, 23, 11, 1)
            case 104..<120:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (11, 1, 20, 10, 1)
            case 84..<104:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (11, 1, 19, 10, 1)
            case 72..<84:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (0, 0, 15, 0, 0)
            default:
                (titleSize, titleLines, sizeSize, captionSize, captionLines) = (0, 0, 11, 0, 0)
            }
            let radius = diameter / 2
            func width(atOffset offset: CGFloat) -> CGFloat {
                let usableRadius = radius * 0.93
                let distance = min(abs(offset), usableRadius)
                return max(2 * (usableRadius * usableRadius - distance * distance).squareRoot(), 0)
            }

            sizeHeight = sizeSize * 1.2
            sizeWidth = width(atOffset: sizeHeight / 2)

            titleHeight = CGFloat(titleLines) * (titleSize * 1.24)
            titleOffset = -((sizeHeight + titleHeight) / 2) - 1
            titleWidth = width(atOffset: titleOffset - (titleHeight / 2) + (titleSize * 0.4))

            captionHeight = CGFloat(captionLines) * (captionSize * 1.32)
            captionOffset = ((sizeHeight + captionHeight) / 2) + 2
            captionWidth = width(atOffset: captionOffset + (captionHeight / 2) - (captionSize * 0.4))
        }
    }
}

/// Names the pointed-at item in the corner of the map when the
/// middle is too small or scrolled out of view.
struct MapCornerReadout: View, Equatable {
    let readout: DiskMapReadout

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(readout.title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(readout.size)
                    .monospacedDigit()
                    .fixedSize()
                if let caption = readout.status ?? readout.detail {
                    Text(caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .font(.callout)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 230, alignment: .leading)
        .floatingSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
