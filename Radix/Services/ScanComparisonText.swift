import Foundation

/// What a comparison says in words.
nonisolated enum ScanComparisonText {
    /// With a sign, which also says without color whether space was added or freed.
    static func signedSize(_ size: Int64) -> String {
        if size == 0 { return RadixFormatters.size(0) }
        return (size > 0 ? "+" : "\u{2212}") + RadixFormatters.size(size == .min ? .max : abs(size))
    }

    static func freed(_ size: Int64) -> String {
        String(localized: "\(RadixFormatters.size(size)) freed", comment: "How much space the changes in a folder freed between two scans.")
    }

    static func added(_ size: Int64) -> String {
        String(localized: "\(RadixFormatters.size(size)) added", comment: "How much space the changes in a folder added between two scans.")
    }

    static func amount(_ size: Int64, on side: ScanComparisonSide) -> String {
        switch side {
        case .freed: freed(size)
        case .added: added(size)
        }
    }

    static func changes(_ count: Int) -> String {
        String(localized: "\(count) changes", comment: "How many items changed inside a folder between two scans.")
    }

    static func sizes(before: Int64, after: Int64) -> String {
        String(
            localized: "\(RadixFormatters.size(before)) → \(RadixFormatters.size(after))",
            comment: "The size of an item in the earlier scan and in the later scan."
        )
    }

    /// Nil when nothing moved in or out.
    static func moved(_ size: Int64) -> String? {
        if size == 0 { return nil }
        let amount = RadixFormatters.size(size == .min ? .max : abs(size))
        return size > 0
            ? String(localized: "\(amount) moved in", comment: "How much was moved into a folder from other folders between two scans.")
            : String(localized: "\(amount) moved out", comment: "How much was moved from a folder to other folders between two scans.")
    }

    /// What happened to an item, for the readout of the map.
    static func detail(of item: ScanComparisonItem) -> String {
        switch item.kind {
        case .grew?, .shrank?:
            return sizes(before: item.beforeAllocatedSize ?? 0, after: item.afterAllocatedSize ?? 0)
        case let kind?:
            return kind.title
        case nil:
            guard item.increasedAllocatedSize > 0, item.reclaimedAllocatedSize > 0 else {
                return changes(item.changeCount)
            }
            return [added(item.increasedAllocatedSize), freed(item.reclaimedAllocatedSize)].joined(separator: " · ")
        }
    }

    static func dates(of comparison: ScanComparison) -> String {
        let (before, after) = formattedDates(of: comparison)
        return "\(before) → \(after)"
    }

    static func spokenDates(of comparison: ScanComparison) -> String {
        let (before, after) = formattedDates(of: comparison)
        return String(
            localized: "Changes from \(before) to \(after)",
            comment: "Accessibility label with the dates of the two scans in a comparison."
        )
    }

    static func fullDates(of comparison: ScanComparison) -> String {
        "\(RadixFormatters.date(comparison.before.comparisonDate)) → \(RadixFormatters.date(comparison.after.comparisonDate))"
    }

    /// Scans of the same day need their times.
    private static func formattedDates(of comparison: ScanComparison) -> (before: String, after: String) {
        let before = comparison.before.comparisonDate
        let after = comparison.after.comparisonDate
        guard Calendar.current.isDate(before, inSameDayAs: after) else {
            return (before.formatted(date: .abbreviated, time: .omitted), after.formatted(date: .abbreviated, time: .omitted))
        }
        return (before.formatted(date: .abbreviated, time: .shortened), after.formatted(date: .omitted, time: .shortened))
    }

    /// How long before the later scan the earlier one was made.
    static func age(of earlier: Date, before later: Date) -> String? {
        guard let age = duration(from: earlier, to: later) else { return nil }
        return String(localized: "\(age) earlier", comment: "How long before another scan a scan was made, such as “3 weeks earlier”.")
    }

    /// A short date for each scan: with the time only if another one was made that day, and with
    /// the year only if it isn't the later scan's.
    static func dates(
        of scans: [ScanComparisonCandidate], later: ScanComparisonCandidate?
    ) -> [ScanComparisonCandidate.ID: String] {
        let calendar = Calendar.current
        let days = scans.map { calendar.startOfDay(for: $0.scanDate) }
        let scansPerDay = days.reduce(into: [Date: Int]()) { $0[$1, default: 0] += 1 }
        let year = later.map { calendar.component(.year, from: $0.scanDate) }

        var dates: [ScanComparisonCandidate.ID: String] = [:]
        for (scan, day) in zip(scans, days) {
            var format = Date.FormatStyle.dateTime.month(.abbreviated).day()
            if let year, calendar.component(.year, from: scan.scanDate) != year { format = format.year() }
            if scansPerDay[day, default: 0] > 1 { format = format.hour().minute() }
            dates[scan.id] = scan.scanDate.formatted(format)
        }
        return dates
    }

    /// Versions of one scan have the same date, so their sizes tell them apart.
    static func menuTitles(of scans: [ScanComparisonCandidate]) -> [ScanComparisonCandidate.ID: String] {
        let dates = dates(of: scans, later: scans.first)
        let uses = dates.values.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        return scans.reduce(into: [:]) { titles, scan in
            let date = dates[scan.id] ?? ""
            titles[scan.id] = uses[date, default: 0] > 1
                ? "\(date) · \(RadixFormatters.size(scan.totalAllocatedSize))" : date
        }
    }

    static func sizeChange(from earlier: ScanComparisonCandidate, to later: ScanComparisonCandidate) -> String {
        let delta = later.totalAllocatedSize - earlier.totalAllocatedSize
        return delta == 0
            ? String(localized: "Same size", comment: "Shown next to an earlier scan that is as large as the later one.")
            : signedSize(delta)
    }

    /// The difference between two scans, and the time between them.
    static func change(from earlier: ScanComparisonCandidate, to later: ScanComparisonCandidate) -> String {
        let size = sizeChange(from: earlier, to: later)
        guard earlier.totalAllocatedSize != later.totalAllocatedSize,
              let duration = duration(from: earlier.scanDate, to: later.scanDate) else { return size }
        return String(
            localized: "\(size) in \(duration)",
            comment: "How much the size changed between two scans, and the time between them, such as “+15.9 GB in 26 days”."
        )
    }

    private static func duration(from earlier: Date, to later: Date) -> String? {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.year, .month, .day, .hour, .minute]
        guard later.timeIntervalSince(earlier) >= 60 else { return nil }
        return formatter.string(from: earlier, to: later)
    }

    static var differentSettings: String {
        String(localized: "These scans used different settings, so some items may only look added or removed.", comment: "Note about comparing two scans that used different settings.")
    }

    static var unknownSettings: String {
        String(localized: "One of these scans doesn’t say which settings it used, so some items may only look added or removed.", comment: "Note about comparing two scans when the settings of one are unknown.")
    }

    /// Without a changed item the scans can still differ, such as in a folder that is summarized.
    static func noChanges(in summary: ScanComparisonSummary) -> (title: String, description: String) {
        if summary.allocatedDelta == 0, summary.beforeFileCount == summary.afterFileCount,
           summary.beforeDirectoryCount == summary.afterDirectoryCount {
            return (
                String(localized: "No Changes", comment: "Title shown when two scans are the same."),
                String(localized: "Radix found no differences between these scans.", comment: "Shown when two scans are the same.")
            )
        }
        return (
            String(localized: "No Changed Items Found", comment: "Title shown when the totals of two scans differ, but no single item does."),
            summary.allocatedDelta == 0
                ? String(localized: "The number of items is different, but Radix can’t tell which ones changed.", comment: "Shown when two scans have different numbers of files or folders, but no single change was found.")
                : String(localized: "The total size changed by \(signedSize(summary.allocatedDelta)), but Radix can’t tell which items changed.", comment: "Shown when two scans have different total sizes, but no single change was found. The size has a plus or minus sign.")
        )
    }

    static func notes(on coverage: ScanComparisonCoverage) -> [String] {
        coverage.issues.map { issue in
            switch issue {
            case .differentScanOptions: differentSettings
            case .unknownScanOptions: unknownSettings
            case .beforeIncomplete:
                String(localized: "The earlier scan was stopped before it finished.", comment: "Note about a comparison whose earlier scan is incomplete.")
            case .afterIncomplete:
                String(localized: "The later scan was stopped before it finished.", comment: "Note about a comparison whose later scan is incomplete.")
            case .beforeWarnings(let count):
                String(localized: "\(count) locations couldn’t be read in the earlier scan. Changes there are left out.", comment: "Note about a comparison whose earlier scan has unreadable locations.")
            case .afterWarnings(let count):
                String(localized: "\(count) locations couldn’t be read in the later scan. Changes there are left out.", comment: "Note about a comparison whose later scan has unreadable locations.")
            }
        }
    }
}

nonisolated extension DiskMapReadout {
    /// The open folder of a comparison.
    static func comparedFolder(
        _ folder: ScanComparisonItem?, movedSize: Int64, in comparison: ScanComparison
    ) -> DiskMapReadout {
        let before = folder.map(\.beforeAllocatedSize) ?? comparison.summary.beforeAllocatedSize
        let after = folder.map(\.afterAllocatedSize) ?? comparison.summary.afterAllocatedSize
        return DiskMapReadout(
            title: folder?.name ?? comparison.after.displayName,
            size: ScanComparisonText.signedSize(folder?.allocatedDelta ?? comparison.summary.allocatedDelta),
            detail: [
                ScanComparisonText.sizes(before: before ?? 0, after: after ?? 0),
                ScanComparisonText.moved(movedSize),
            ].compactMap { $0 }.joined(separator: " · ")
        )
    }

    static func changedItem(_ item: ScanComparisonItem, inFolder folderPath: String, of comparison: ScanComparison) -> DiskMapReadout {
        var readout = DiskMapReadout(
            title: item.name,
            size: ScanComparisonText.signedSize(item.allocatedDelta),
            detail: ScanComparisonText.detail(of: item)
        )
        readout.location = location(of: item.parentPath, inFolder: folderPath, of: comparison)
        return readout
    }

    /// The folders from the open folder down to `path`, or nil when that is the open folder.
    static func location(of path: String, inFolder folderPath: String, of comparison: ScanComparison) -> String? {
        let names = comparison.changeTree.nodes(to: path)
            .drop { !folderPath.isEmpty && $0.relativePath != folderPath }
            .dropFirst(folderPath.isEmpty ? 0 : 1)
            .map(\.name)
        return names.isEmpty ? nil : names.joined(separator: " › ")
    }
}
