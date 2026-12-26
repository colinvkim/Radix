import SwiftUI

nonisolated enum SunburstColorRole: Hashable, Sendable {
    case normal
    case aggregate
    case freeSpace

    init(nodeID: String?, isAggregate: Bool) {
        // Neither is one item, so neither has a color of its own.
        if isAggregate || DiskMapFreeSpaceVisualization.isUnlistedSpaceNodeID(nodeID) {
            self = .aggregate
        } else if DiskMapFreeSpaceVisualization.isFreeSpaceNodeID(nodeID) {
            self = .freeSpace
        } else {
            self = .normal
        }
    }
}

nonisolated struct SunburstColorToken: Hashable, Sendable {
    let role: SunburstColorRole
    let branchID: String
    let localID: String
    let branchIndex: Int
    let siblingIndex: Int
    let siblingCount: Int
    let depth: Int

    init(
        branchID: String,
        localID: String,
        branchIndex: Int,
        siblingIndex: Int,
        siblingCount: Int,
        depth: Int,
        role: SunburstColorRole
    ) {
        self.role = role
        self.branchID = branchID
        self.localID = localID
        self.branchIndex = max(branchIndex, 0)
        self.siblingIndex = max(siblingIndex, 0)
        self.siblingCount = max(siblingCount, 1)
        self.depth = max(depth, 0)
    }

    static func single(
        id: String,
        depth: Int = 0,
        role: SunburstColorRole = .normal
    ) -> SunburstColorToken {
        SunburstColorToken(
            branchID: id,
            localID: id,
            branchIndex: 0,
            siblingIndex: 0,
            siblingCount: 1,
            depth: depth,
            role: role
        )
    }
}

nonisolated struct DiskMapColorComponents: Equatable, Hashable, Sendable {
    let hue: Double
    let saturation: Double
    let brightness: Double

    nonisolated var color: Color {
        Color(hue: hue, saturation: saturation, brightness: brightness)
    }
}

nonisolated enum DiskMapColorMath {
    private static let fnvPrime: UInt64 = 1_099_511_628_211
    private static let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037

    static func stableHash(for key: String) -> UInt64 {
        var hash = fnvOffsetBasis
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= fnvPrime
        }
        return hash
    }

    static func stableUnitInterval(for key: String) -> Double {
        Double(stableHash(for: key)) / Double(UInt64.max)
    }

    static func centered(_ value: Double) -> Double {
        value - 0.5
    }

    static func normalizedHue(_ value: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: 1)
        return remainder >= 0 ? remainder : remainder + 1
    }

    static func clamped(_ value: Double, lower: Double, upper: Double) -> Double {
        min(max(value, lower), upper)
    }
}

nonisolated enum SunburstColorResolver {
    nonisolated static func color(for token: SunburstColorToken) -> Color {
        components(for: token).color
    }

    nonisolated static func components(for token: SunburstColorToken) -> DiskMapColorComponents {
        switch token.role {
        case .aggregate:
            return DiskMapColorComponents(hue: 0, saturation: 0, brightness: 0.55)
        case .freeSpace:
            return DiskMapColorComponents(hue: 0, saturation: 0, brightness: 0.62)
        case .normal:
            break
        }

        let localUnit = DiskMapColorMath.stableUnitInterval(for: token.localID)
        let localVariant = DiskMapColorMath.centered(localUnit)
        let depthTone = min(Double(token.depth), 6)
        let hue = DiskMapColorMath.normalizedHue(
            DiskMapPalette.hue(at: token.branchIndex)
                + (token.branchID == token.localID ? 0 : localVariant * 0.1)
        )
        let saturation = DiskMapColorMath.clamped(
            0.74
                - (depthTone * 0.035)
                + (localVariant * 0.08),
            lower: 0.48,
            upper: 0.86
        ) * DiskMapPalette.saturationScale(at: token.branchIndex)
        let brightness = DiskMapColorMath.clamped(
            0.84
                - (depthTone * 0.055)
                + (variantBrightnessOffset(for: token.localID) * 0.035),
            lower: 0.48,
            upper: 0.9
        )

        return DiskMapColorComponents(
            hue: hue,
            saturation: saturation,
            brightness: brightness
        )
    }

    private nonisolated static func variantBrightnessOffset(for key: String) -> Double {
        switch DiskMapColorMath.stableHash(for: key) % 4 {
        case 0:
            return 0.5
        case 1:
            return -0.5
        case 2:
            return 1
        default:
            return -1
        }
    }

}
