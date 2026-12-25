import Foundation
import os

/// Sorts records for the file browser. Rows that tie are ordered by name and then
/// by path, both with `localizedStandardCompare`.
///
/// That comparison takes a process-wide lock, so more threads make it slower. The
/// records are therefore first sorted on all cores by an approximation of it. Then
/// the real comparison checks each neighboring pair that the approximation is not
/// certain about, and rows in the wrong place are moved.
///
/// The real comparison contradicts itself for a few unusual names, for example ones
/// with full-width digits. Those have no correct order, only a repeatable one.
nonisolated struct FileNodeSorting: Sendable {
    private struct Row: BitwiseCopyable, Sendable {
        /// The first sort key.
        let key: UInt64
        /// The start of the approximate name.
        let name: UInt64
        let offset: UInt32
    }

    /// So few rows are sorted soon enough with the real comparison alone.
    static let maximumCountForDirectSort = 10_000

    private let records: FileNodeRecords
    /// Sort fields as integers that sort the same way, split where the name applies.
    private let keysBeforeName: [[UInt64]]
    private let keysAfterName: [[UInt64]]
    private let isNameDescending: Bool

    /// Returns the offsets of `records` in sorted order.
    static func sortedOffsets(
        of records: FileNodeRecords,
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore?,
        cancellation: ParallelCancellation
    ) throws -> [UInt32] {
        try cancellation.check()
        guard !sortOrder.isEmpty else { return (0..<records.count).map { UInt32($0) } }
        let sorting = try FileNodeSorting(
            records: records,
            sortOrder: sortOrder,
            fileTreeStore: fileTreeStore,
            cancellation: cancellation
        )
        guard records.count > maximumCountForDirectSort else {
            var rows = (0..<records.count).map { offset in
                Row(key: sorting.keysBeforeName.first?[offset] ?? 0, name: 0, offset: UInt32(offset))
            }
            return try CancellableSort.sorted(&rows, cancellationCheck: cancellation.check) {
                sorting.precedes($0, $1)
            }.map(\.offset)
        }
        return try ApproximateTextOrder.current.withComparer { approximation in
            try sorting.sortedOffsets(by: approximation, cancellation: cancellation)
        }
    }

    private func sortedOffsets(
        by approximation: ApproximateTextOrder.Comparer,
        cancellation: ParallelCancellation
    ) throws -> [UInt32] {
        var rows = try ParallelWork.values(count: records.count, cancellation: cancellation) { offset in
            Row(
                key: keysBeforeName.first?[offset] ?? 0,
                name: records[offset].withDisplayNameBytes(approximation.prefix),
                offset: UInt32(offset)
            )
        }
        try ParallelWork.sort(&rows, cancellation: cancellation) { approximatelyPrecedes($0, $1, approximation) }
        try repair(&rows, sortedBy: approximation, cancellation: cancellation)
        try cancellation.check()
        return rows.map(\.offset)
    }

    private init(
        records: FileNodeRecords,
        sortOrder: [FileNodeTableComparator],
        fileTreeStore: FileTreeStore?,
        cancellation: ParallelCancellation
    ) throws {
        func keys(_ fields: ArraySlice<FileNodeTableComparator>) throws -> [[UInt64]] {
            // Once names are equal, sorting by name again changes nothing.
            try fields.filter { $0.field != .name }.map {
                try Self.keys(for: $0, of: records, fileTreeStore: fileTreeStore, cancellation: cancellation)
            }
        }
        let namePosition = sortOrder.firstIndex { $0.field == .name } ?? sortOrder.endIndex
        self.records = records
        keysBeforeName = try keys(sortOrder[..<namePosition])
        keysAfterName = try keys(sortOrder[namePosition...])
        isNameDescending = sortOrder[namePosition...].first?.order == .reverse
    }

    private static func keys(
        for comparator: FileNodeTableComparator,
        of records: FileNodeRecords,
        fileTreeStore: FileTreeStore?,
        cancellation: ParallelCancellation
    ) throws -> [UInt64] {
        let kindTitles = comparator.field == .itemKind ? FileNodeKindLabel.allCases.map(\.title) : []
        let kindRanks = kindTitles.map { title in
            kindTitles.count { $0.localizedStandardCompare(title) == .orderedAscending }
        }
        let reversal: UInt64 = comparator.order == .reverse ? .max : 0
        return try ParallelWork.values(count: records.count, cancellation: cancellation) { offset in
            let record = records[offset]
            let key: UInt64 = switch comparator.field {
            case .name:
                0
            case .allocatedSize:
                sortKey(record.pointee.allocatedSize)
            case .itemKind:
                UInt64(kindRanks[record.kindLabel.rawValue])
            case .descendantFileCount:
                record.pointee.isPackage
                    && FileBrowserPackageContents.areHidden(for: record.pointee, fileTreeStore: fileTreeStore)
                    ? sortKey(0)
                    : sortKey(Int64(record.pointee.descendantFileCount))
            case .lastModified:
                record.lastModified.map { sortKey(date: $0) } ?? 0
            }
            return key ^ reversal
        }
    }

    private static func sortKey(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: value) ^ (1 << 63)
    }

    private static func sortKey(date: Date) -> UInt64 {
        let value = date.timeIntervalSinceReferenceDate + 0  // Turns -0 into 0.
        return value < 0 ? ~value.bitPattern : value.bitPattern | (1 << 63)
    }

    private static func firstDifference(in keys: some Sequence<[UInt64]>, _ lhs: Row, _ rhs: Row) -> Bool? {
        for keys in keys {
            let lhsKey = keys[Int(lhs.offset)]
            let rhsKey = keys[Int(rhs.offset)]
            if lhsKey != rhsKey { return lhsKey < rhsKey }
        }
        return nil
    }

    private func record(_ row: Row) -> UnsafePointer<FileNodeRecord> { records[Int(row.offset)] }

    private func approximatelyPrecedes(_ lhs: Row, _ rhs: Row, _ approximation: ApproximateTextOrder.Comparer) -> Bool {
        if lhs.key == rhs.key, keysBeforeName.count < 2, lhs.name != rhs.name {
            return (lhs.name < rhs.name) != isNameDescending
        }
        return approximateOrder(lhs, rhs, approximation).precedes
    }

    private func approximateOrder(
        _ lhs: Row,
        _ rhs: Row,
        _ approximation: ApproximateTextOrder.Comparer
    ) -> (precedes: Bool, isCertain: Bool) {
        if lhs.key != rhs.key { return (lhs.key < rhs.key, true) }
        if keysBeforeName.count > 1, let result = Self.firstDifference(in: keysBeforeName.dropFirst(), lhs, rhs) {
            return (result, true)
        }
        let names = record(lhs).withDisplayNameBytes { lhs in
            record(rhs).withDisplayNameBytes { rhs in approximation.compare(lhs, rhs) }
        }
        if names.order != 0 { return ((names.order < 0) != isNameDescending, names.isCertain) }
        if let result = Self.firstDifference(in: keysAfterName, lhs, rhs) { return (result, true) }
        // Equal names are in different folders, which usually decide.
        let folders = record(lhs).withPathParts { lhs, _ in
            record(rhs).withPathParts { rhs, _ -> (order: Int, isCertain: Bool)? in
                guard let lhs, let rhs else { return nil }
                return approximation.compareFolders(lhs, rhs)
            }
        }
        let ids = folders ?? record(lhs).withIDBytes { lhs in
            record(rhs).withIDBytes { rhs in approximation.compare(lhs, rhs) }
        }
        return (ids.order == 0 ? lhs.offset < rhs.offset : ids.order < 0, ids.isCertain)
    }

    private func precedes(_ lhs: Row, _ rhs: Row) -> Bool {
        if lhs.key != rhs.key { return lhs.key < rhs.key }
        if keysBeforeName.count > 1, let result = Self.firstDifference(in: keysBeforeName.dropFirst(), lhs, rhs) {
            return result
        }
        let names = record(lhs).displayName.localizedStandardCompare(record(rhs).displayName)
        if names != .orderedSame { return (names == .orderedAscending) != isNameDescending }
        if let result = Self.firstDifference(in: keysAfterName, lhs, rhs) { return result }
        let ids = record(lhs).id.localizedStandardCompare(record(rhs).id)
        return ids == .orderedSame ? lhs.offset < rhs.offset : ids == .orderedAscending
    }

    // MARK: - Repair

    private func repair(
        _ rows: inout [Row],
        sortedBy approximation: ApproximateTextOrder.Comparer,
        cancellation: ParallelCancellation
    ) throws {
        var comparisonCount = 0
        func precedes(_ lhs: Row, _ rhs: Row) throws -> Bool {
            if comparisonCount.isMultiple(of: 1_024) { try cancellation.check() }
            comparisonCount += 1
            return self.precedes(lhs, rhs)
        }

        let sortedRows = rows
        let uncertainPositions = try ParallelWork.mapRanges(of: rows.count, cancellation: cancellation) { range in
            range.filter { position in
                position > 0
                    && !approximateOrder(sortedRows[position - 1], sortedRows[position], approximation).isCertain
            }
        }
        var bounds = [0]
        for position in uncertainPositions.joined() where try precedes(rows[position], rows[position - 1]) {
            bounds.append(position)
        }
        guard bounds.count <= rows.count / 8 else {
            // The approximation does not suit this text.
            return try rows.sort(by: precedes)
        }
        bounds.append(rows.count)
        while bounds.count > 2 {
            var merged = [0]
            for run in stride(from: 0, to: bounds.count - 1, by: 2) {
                if run + 2 < bounds.count {
                    try Self.merge(&rows, from: bounds[run], middle: bounds[run + 1], to: bounds[run + 2], by: precedes)
                }
                merged.append(bounds[min(run + 2, bounds.count - 1)])
            }
            bounds = merged
        }
    }

    /// Merges two sorted runs that are mostly in place already.
    private static func merge(
        _ rows: inout [Row],
        from low: Int,
        middle: Int,
        to high: Int,
        by precedes: (Row, Row) throws -> Bool
    ) rethrows {
        let first = rows[middle]
        let last = rows[middle - 1]
        let start = try rows[low..<middle].partitioningIndex { try precedes(first, $0) }
        let end = try rows[middle..<high].partitioningIndex { try precedes(last, $0) }
        guard start < middle else { return }

        let left = Array(rows[start..<middle])
        var leftPosition = 0
        var rightPosition = middle
        var output = start
        while leftPosition < left.count, rightPosition < end {
            let right = rows[rightPosition]
            let leftEnd = try left.firstIndexByDoubling(from: leftPosition, to: left.count) { try precedes(right, $0) }
            while leftPosition < leftEnd {
                rows[output] = left[leftPosition]
                leftPosition += 1
                output += 1
            }
            guard leftPosition < left.count else { break }
            let next = left[leftPosition]
            // The first one belongs before `next`. Asking again could give another answer.
            let rightEnd = try rows.firstIndexByDoubling(from: rightPosition + 1, to: end) { try precedes(next, $0) }
            while rightPosition < rightEnd {
                rows[output] = rows[rightPosition]
                rightPosition += 1
                output += 1
            }
        }
        while leftPosition < left.count {
            rows[output] = left[leftPosition]
            leftPosition += 1
            output += 1
        }
    }
}

nonisolated private extension Array {
    /// Like `partitioningIndex`, but cheap when the answer is near `start`.
    func firstIndexByDoubling(
        from start: Int,
        to end: Int,
        where isInSecondPart: (Element) throws -> Bool
    ) rethrows -> Int {
        var low = start
        var step = 1
        while low + step <= end {
            if try isInSecondPart(self[low + step - 1]) {
                return try self[low..<low + step - 1].partitioningIndex(where: isInSecondPart)
            }
            low += step
            step *= 2
        }
        return try self[low..<end].partitioningIndex(where: isInSecondPart)
    }
}

/// Orders text almost like `localizedStandardCompare`: numbers by value, symbols as
/// the current locale orders them, and case only between otherwise equal texts.
///
/// It is certain about two texts whose first real difference is between ASCII
/// characters or short numbers, unless the locale sorts some letter groups as one.
nonisolated struct ApproximateTextOrder: Sendable {
    private static let firstCertainRank: UInt8 = 0x20
    private static let digitRankSource = 0x30
    /// Keeps numbers clear of any limit of the real comparison.
    private static let maximumCertainDigitCount = 15

    /// Sorts like the ASCII characters do when it is from `firstCertainRank` to 0x7F.
    private let ranks: [UInt8]
    private let lowercaseFirst: Bool
    private var canBeCertain = false

    private static let cached = OSAllocatedUnfairLock<(locale: Locale, order: Self)?>(initialState: nil)

    /// The order for the current locale, which takes about 10 milliseconds to examine.
    static var current: Self {
        let locale = Locale.current
        if let cached = cached.withLock({ $0 }), cached.locale == locale { return cached.order }
        let order = Self()
        cached.withLock { $0 = (locale, order) }
        return order
    }

    init() {
        let characters = (UInt8(0x20)...0x7E).filter { !(0x41...0x5A).contains($0) }
        let sorted = characters.map { (byte: $0, text: String(UnicodeScalar($0))) }
            .sorted { $0.text.localizedStandardCompare($1.text) == .orderedAscending }
        var ranks = (0...UInt8.max).map { $0 < 0x80 ? 1 : $0 }
        for (rank, character) in sorted.enumerated() {
            ranks[Int(character.byte)] = Self.firstCertainRank + UInt8(rank)
        }
        for byte in 0x41...0x5A { ranks[byte] = ranks[byte + 0x20] }
        self.ranks = ranks
        lowercaseFirst = "a".localizedStandardCompare("A") == .orderedAscending
        canBeCertain = sortsCharactersOneByOne()
    }

    /// Whether the locale sorts each ASCII character by itself. Danish, for example,
    /// sorts "aa" after "z", and Hungarian sorts "cs" and "dzs" as letters.
    private func sortsCharactersOneByOne() -> Bool {
        func isBefore(_ lhs: String, _ rhs: String) -> Bool {
            lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        // In Turkish, "I" and "i" are different letters.
        for lowercase in UInt8(0x61)...0x7A {
            let lower = String(UnicodeScalar(lowercase))
            let upper = String(UnicodeScalar(lowercase - 0x20))
            guard isBefore(upper + "a", lower + "b"), isBefore(lower + "a", upper + "b") else { return false }
        }

        let characters = (UInt8(0x20)...0x7E).map { String(UnicodeScalar($0)) }
        let letters = (UInt8(0x61)...0x7A).map { String(UnicodeScalar($0)) }
        let pairs = characters.flatMap { first in characters.map { first + $0 } }
        let triples = letters.flatMap { first in letters.flatMap { second in letters.map { first + second + $0 } } }
        var certain = self
        certain.canBeCertain = true
        let texts = (characters + pairs + triples).sorted { certain.compare($0, $1).order < 0 }
        return zip(texts, texts.dropFirst()).allSatisfy { lhs, rhs in
            !certain.compare(lhs, rhs).isCertain || isBefore(lhs, rhs)
        }
    }

    /// The order for comparing the texts of `count` items. It is `nil` if examining the
    /// locale would take longer than it saves.
    static func current(forComparing count: Int) -> Self? {
        count > 1_000 ? current : nil
    }

    /// The order is negative, zero or positive. It is zero only for identical texts.
    func compare(_ lhs: String, _ rhs: String) -> (order: Int, isCertain: Bool) {
        var lhs = lhs
        var rhs = rhs
        return withComparer { comparer in
            lhs.withUTF8 { lhs in rhs.withUTF8 { rhs in comparer.compare(lhs, rhs) } }
        }
    }

    func withComparer<Value>(_ body: (Comparer) throws -> Value) rethrows -> Value {
        try ranks.withUnsafeBufferPointer { ranks in
            try body(Comparer(ranks: ranks.baseAddress!, lowercaseFirst: lowercaseFirst, canBeCertain: canBeCertain))
        }
    }

    /// Does the work without owning the ranks. Many threads that count references to
    /// one array slow each other down more than the comparisons take.
    struct Comparer: @unchecked Sendable {
        fileprivate let ranks: UnsafePointer<UInt8>
        fileprivate let lowercaseFirst: Bool
        fileprivate let canBeCertain: Bool

        /// The start of the text as an integer. Unequal values sort like the texts.
        func prefix(of text: UnsafeBufferPointer<UInt8>) -> UInt64 {
            var result: UInt64 = 0
            var count = 0
            func append(_ value: UInt8) {
                guard count < 8 else { return }
                result |= UInt64(value) << UInt64(56 - count * 8)
                count += 1
            }
            var position = 0
            while position < text.count, count < 8 {
                if Self.isDigit(text[position]) {
                    let number = Self.number(in: text, at: &position)
                    append(ranks[ApproximateTextOrder.digitRankSource])
                    append(UInt8(clamping: number.count + 1))
                    for digit in number.prefix(8) { append(digit) }
                } else {
                    append(ranks[Int(text[position])])
                    position += 1
                }
            }
            return result
        }

        /// The order is negative, zero or positive. It is zero only for identical texts.
        func compare(
            _ lhs: UnsafeBufferPointer<UInt8>,
            _ rhs: UnsafeBufferPointer<UInt8>
        ) -> (order: Int, isCertain: Bool) {
            let sharedCount = min(lhs.count, rhs.count)
            let difference = Self.sharedPrefixCount(lhs, rhs)
            if difference == lhs.count, difference == rhs.count { return (0, true) }

            var lhsPosition = difference
            while lhsPosition > 0, Self.isDigit(lhs[lhsPosition - 1]) { lhsPosition -= 1 }
            var rhsPosition = lhsPosition
            var isCertain = canBeCertain && (lhsPosition == 0 || lhs[lhsPosition - 1] < 0x80)

            func isPlainAtPositions() -> Bool {
                isPlain(lhs, lhsPosition) && isPlain(lhs, lhsPosition + 1)
                    && isPlain(rhs, rhsPosition) && isPlain(rhs, rhsPosition + 1)
            }

            while lhsPosition < lhs.count, rhsPosition < rhs.count {
                if Self.isDigit(lhs[lhsPosition]), Self.isDigit(rhs[rhsPosition]) {
                    let starts = (lhs: lhsPosition, rhs: rhsPosition)
                    let lhsNumber = Self.number(in: lhs, at: &lhsPosition)
                    let rhsNumber = Self.number(in: rhs, at: &rhsPosition)
                    isCertain = isCertain
                        && lhsPosition - starts.lhs <= ApproximateTextOrder.maximumCertainDigitCount
                        && rhsPosition - starts.rhs <= ApproximateTextOrder.maximumCertainDigitCount
                        && isPlain(lhs, lhsPosition) && isPlain(rhs, rhsPosition)
                    if lhsNumber.count != rhsNumber.count { return (lhsNumber.count - rhsNumber.count, isCertain) }
                    for (lhsDigit, rhsDigit) in zip(lhsNumber, rhsNumber) where lhsDigit != rhsDigit {
                        return (Int(lhsDigit) - Int(rhsDigit), isCertain)
                    }
                    // Equal numbers with different leading zeros.
                    if lhsPosition - starts.lhs != rhsPosition - starts.rhs { isCertain = false }
                } else {
                    let lhsRank = rank(of: lhs[lhsPosition])
                    let rhsRank = rank(of: rhs[rhsPosition])
                    if lhsRank != rhsRank {
                        return (Int(lhsRank) - Int(rhsRank), isCertain && isPlainAtPositions())
                    }
                    isCertain = isCertain && isPlain(lhs, lhsPosition)
                    lhsPosition += 1
                    rhsPosition += 1
                }
            }
            if lhsPosition < lhs.count || rhsPosition < rhs.count {
                return (lhsPosition < lhs.count ? 1 : -1, isCertain && isPlainAtPositions())
            }
            // The texts differ in case or leading zeros only.
            guard difference < sharedCount else { return (lhs.count - rhs.count, false) }
            let order = Int(lhs[difference]) - Int(rhs[difference])
            return (lowercaseFirst ? -order : order, false)
        }

        /// The order of two paths that go on below these folders, unless it takes more
        /// than the first difference between the folders to tell.
        func compareFolders(
            _ lhs: UnsafeBufferPointer<UInt8>,
            _ rhs: UnsafeBufferPointer<UInt8>
        ) -> (order: Int, isCertain: Bool)? {
            let difference = Self.sharedPrefixCount(lhs, rhs)
            guard difference < min(lhs.count, rhs.count),
                  !Self.isDigit(lhs[difference]), !Self.isDigit(rhs[difference]),
                  difference == 0 || !Self.isDigit(lhs[difference - 1]) else { return nil }
            let order = Int(ranks[Int(lhs[difference])]) - Int(ranks[Int(rhs[difference])])
            guard order != 0 else { return nil }
            // What follows a folder is a "/", which is plain.
            let isCertain = canBeCertain && (difference == 0 || lhs[difference - 1] < 0x80)
                && isPlain(lhs, difference) && isPlain(lhs, difference + 1)
                && isPlain(rhs, difference) && isPlain(rhs, difference + 1)
            return (order, isCertain)
        }

        /// Paths often share a long start, so this skips it in words.
        private static func sharedPrefixCount(
            _ lhs: UnsafeBufferPointer<UInt8>,
            _ rhs: UnsafeBufferPointer<UInt8>
        ) -> Int {
            let sharedCount = min(lhs.count, rhs.count)
            var count = 0
            let lhsBytes = UnsafeRawBufferPointer(lhs)
            let rhsBytes = UnsafeRawBufferPointer(rhs)
            while count + 8 <= sharedCount,
                  lhsBytes.loadUnaligned(fromByteOffset: count, as: UInt64.self)
                    == rhsBytes.loadUnaligned(fromByteOffset: count, as: UInt64.self) {
                count += 8
            }
            while count < sharedCount, lhs[count] == rhs[count] { count += 1 }
            return count
        }

        /// A following character outside ASCII can change how the one before it sorts.
        private func isPlain(_ text: UnsafeBufferPointer<UInt8>, _ position: Int) -> Bool {
            position >= text.count
                || (ApproximateTextOrder.firstCertainRank..<0x80).contains(ranks[Int(text[position])])
        }

        private func rank(of byte: UInt8) -> UInt8 {
            ranks[Self.isDigit(byte) ? ApproximateTextOrder.digitRankSource : Int(byte)]
        }

        private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

        /// The digits of a number without its leading zeros.
        private static func number(
            in text: UnsafeBufferPointer<UInt8>,
            at position: inout Int
        ) -> Slice<UnsafeBufferPointer<UInt8>> {
            while position < text.count, text[position] == 0x30 { position += 1 }
            let start = position
            while position < text.count, isDigit(text[position]) { position += 1 }
            return text[start..<position]
        }
    }
}

nonisolated extension ApproximateTextOrder? {
    /// The same result as the real comparison, which runs only if there is doubt.
    func localizedStandardCompare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard let result = self?.compare(lhs, rhs), result.isCertain else { return lhs.localizedStandardCompare(rhs) }
        return result.order == 0 ? .orderedSame : result.order < 0 ? .orderedAscending : .orderedDescending
    }
}
