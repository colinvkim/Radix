import Foundation

enum SearchNormalizer {
    nonisolated static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// The result of `normalize` for each name. Folding a short text costs mostly the
    /// call itself, so this folds many names as one text.
    nonisolated static func normalize(_ names: [String]) -> [String] {
        guard names.count > 1, names.allSatisfy(isUnaffectedByPreviousLine) else {
            return names.map { normalize($0) }
        }
        let folded = normalize(names.joined(separator: "\n")).utf8
            .split(separator: 0x0A, omittingEmptySubsequences: false)
        guard folded.count == names.count else { return names.map { normalize($0) } }
        return folded.map { String(Substring($0)) }
    }

    /// Whether the name is a single line that starts with a character of its own.
    private nonisolated static func isUnaffectedByPreviousLine(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return true }
        if first.value >= 0x80 {
            switch first.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format: return false
            default: break
            }
        }
        return !name.utf8.contains { $0 == 0x0A || $0 == 0x0D }
    }

    nonisolated static func queryIncludesPath(_ query: String) -> Bool {
        query.contains("/") || query.contains("\\")
    }
}

/// What `SearchNormalizer.normalize` does to ASCII text and to kind labels in the
/// current locale. Names that are plain here can be searched as bytes.
nonisolated struct SearchFolding: Equatable, Sendable {
    /// Marks bytes whose text needs `SearchNormalizer` and `String` matching.
    static let notPlain = UInt8.max

    let bytes: [UInt8]
    let kindLabels: [String]

    init() {
        let ascii = (0..<UInt8(0x80)).map { String(UnicodeScalar($0)) }
        bytes = (0...UInt8.max).map { byte in
            // A carriage return joins the line feed that ends each name.
            guard byte < 0x80, byte != 0x0D else { return Self.notPlain }
            let folded = SearchNormalizer.normalize(ascii[Int(byte)]).utf8
            guard folded.count == 1, let result = folded.first, result < 0x80 else { return Self.notPlain }
            return result
        }
        kindLabels = FileNodeKindLabel.allCases.map { SearchNormalizer.normalize($0.title) }
    }

    /// The result of `SearchNormalizer.normalize`, much sooner if the text is plain.
    func normalize(_ value: String) -> String {
        var value = value
        let folded = value.withUTF8 { text -> String? in
            guard text.allSatisfy({ bytes[Int($0)] != Self.notPlain }) else { return nil }
            return String(unsafeUninitializedCapacity: text.count) { buffer in
                for (offset, byte) in text.enumerated() { buffer[offset] = bytes[Int(byte)] }
                return text.count
            }
        }
        return folded ?? SearchNormalizer.normalize(value)
    }
}
