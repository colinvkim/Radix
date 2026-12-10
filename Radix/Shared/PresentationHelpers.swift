import Foundation
import SwiftUI

private let cachedHomePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

extension ScanTarget {
    var sidebarTitle: String {
        sidebarLabel.title
    }

    var sidebarSymbolName: String {
        sidebarLabel.symbolName
    }

    private var sidebarLabel: (title: String, symbolName: String) {
        switch url.path {
        case "/":
            (displayName, "internaldrive.fill")
        case cachedHomePath:
            (String(localized: "Home", comment: "Sidebar name for the user's home folder."), "house.fill")
        case cachedHomePath + "/Desktop":
            (String(localized: "Desktop", comment: "Sidebar name for the user's Desktop folder."), "desktopcomputer")
        case cachedHomePath + "/Documents":
            (String(localized: "Documents", comment: "Sidebar name for the user's Documents folder."), "doc.on.doc.fill")
        case cachedHomePath + "/Downloads":
            (String(localized: "Downloads", comment: "Sidebar name for the user's Downloads folder."), "arrow.down.circle.fill")
        case cachedHomePath + "/Library":
            (String(localized: "Library", comment: "Sidebar name for the user's Library folder."), "books.vertical.fill")
        case "/Applications":
            (String(localized: "Applications", comment: "Sidebar name for the system Applications folder."), "square.grid.2x2.fill")
        default:
            (displayName, kind == .volume ? "externaldrive.fill" : "folder.fill")
        }
    }
}

extension ScanWarningCategory {
    var symbolName: String {
        switch self {
        case .permissionDenied:
            return "hand.raised.fill"
        case .fileSystem:
            return "exclamationmark.triangle.fill"
        }
    }
}

extension FullDiskAccessStatus {
    var fullDiskAccessSettingsSummary: String {
        switch self {
        case .granted:
            return String(localized: "Full Disk Access is enabled.", comment: "Full Disk Access settings summary when permission is granted.")
        case .notGranted:
            return String(localized: "Full Disk Access is not enabled.", comment: "Full Disk Access settings summary when permission is not granted.")
        case .unknown:
            return String(localized: "Full Disk Access could not be verified.", comment: "Full Disk Access settings summary when permission cannot be determined.")
        }
    }

    var fullDiskAccessSystemImage: String {
        switch self {
        case .granted:
            return "checkmark.circle.fill"
        case .notGranted:
            return "xmark.circle.fill"
        case .unknown:
            return "questionmark.circle.fill"
        }
    }

    var fullDiskAccessColor: Color {
        switch self {
        case .granted:
            return .green
        case .notGranted:
            return .orange
        case .unknown:
            return .secondary
        }
    }
}
