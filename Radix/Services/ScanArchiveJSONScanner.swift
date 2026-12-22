import Foundation

/// A bulk part of an archive before version 6, which stored trees as JSON.
nonisolated protocol ScanArchiveExportedJSON: Decodable, Sendable {
    /// Reads JSON in the exact form Radix exports it, many times faster than
    /// `JSONDecoder`. Returns `nil` for anything else, valid or not, so that the
    /// decoder remains the only judge of unusual and malformed input.
    init?(exportedJSON json: UnsafeBufferPointer<UInt8>)
}

nonisolated extension ScanArchiveCompactNode: ScanArchiveExportedJSON {
    init?(exportedJSON json: UnsafeBufferPointer<UInt8>) {
        var scanner = ScanArchiveJSONScanner(json)
        var (relativePath, explicitID, explicitPath): (String?, String?, String?)
        var payload: ScanArchiveNode?
        let isComplete = scanner.readObject { key, scanner in
            switch key {
            case UInt8(ascii: "x"): scanner.read(into: &relativePath)
            case UInt8(ascii: "i"): scanner.read(into: &explicitID)
            case UInt8(ascii: "p"): scanner.read(into: &explicitPath)
            case UInt8(ascii: "v"): scanner.read(into: &payload)
            default: false
            }
        }
        guard isComplete, scanner.isAtEnd, let payload else { return nil }
        self.init(relativePath: relativePath, explicitID: explicitID, explicitPath: explicitPath, payload: payload)
    }
}

nonisolated extension ScanArchiveNode: ScanArchiveExportedJSON {
    init?(exportedJSON json: UnsafeBufferPointer<UInt8>) {
        var scanner = ScanArchiveJSONScanner(json)
        var node: Self?
        guard scanner.read(into: &node), scanner.isAtEnd, let node else { return nil }
        self = node
    }
}

nonisolated extension ScanArchiveTopology: ScanArchiveExportedJSON {
    init?(exportedJSON json: UnsafeBufferPointer<UInt8>) {
        var scanner = ScanArchiveJSONScanner(json)
        var rootOrdinal: Int?
        var childOrdinals: [String: [Int]]?
        let isComplete = scanner.readObject { key, scanner in
            switch key {
            case UInt8(ascii: "r"): scanner.read(into: &rootOrdinal)
            case UInt8(ascii: "c"): scanner.read(into: &childOrdinals)
            default: false
            }
        }
        guard isComplete, scanner.isAtEnd, let rootOrdinal, let childOrdinals else { return nil }
        self.init(rootOrdinal: rootOrdinal, childOrdinalsByOrdinal: childOrdinals)
    }
}

/// Scans compact JSON without whitespace, escapes, `null`, or repeated keys.
/// Methods return `false` for input outside that subset.
nonisolated struct ScanArchiveJSONScanner {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var position = 0

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { position == bytes.count }

    private var next: UInt8? { position < bytes.count ? bytes[position] : nil }

    private mutating func skip(_ byte: Unicode.Scalar) -> Bool {
        guard next == UInt8(ascii: byte) else { return false }
        position += 1
        return true
    }

    private mutating func skip(word: StaticString) -> Bool {
        let count = word.utf8CodeUnitCount
        guard bytes.count - position >= count,
              memcmp(bytes.baseAddress! + position, word.utf8Start, count) == 0 else { return false }
        position += count
        return true
    }

    /// Calls `readValue` for each member. Every record key is a single letter.
    mutating func readObject(_ readValue: (_ key: UInt8, _ scanner: inout Self) -> Bool) -> Bool {
        guard skip("{") else { return false }
        repeat {
            guard skip("\""), let key = next else { return false }
            position += 1
            guard skip(word: "\":"), readValue(key, &self) else { return false }
        } while skip(",")
        return skip("}")
    }

    mutating func read(into value: inout String?) -> Bool {
        guard value == nil, skip("\"") else { return false }
        let start = position
        var isASCII = true
        while let byte = next, byte != UInt8(ascii: "\"") {
            guard byte >= 0x20, byte != UInt8(ascii: "\\") else { return false }
            if byte >= 0x80 { isASCII = false }
            position += 1
        }
        let contents = UnsafeBufferPointer(rebasing: bytes[start..<position])
        guard skip("\"") else { return false }
        let string = String(decoding: contents, as: UTF8.self)
        // Decoding repairs invalid UTF-8, which then no longer matches its source.
        guard isASCII || string.utf8.elementsEqual(contents) else { return false }
        value = string
        return true
    }

    mutating func read(into value: inout Bool?) -> Bool {
        guard value == nil else { return false }
        if skip(word: "true") {
            value = true
        } else if skip(word: "false") {
            value = false
        } else {
            return false
        }
        return true
    }

    mutating func read<Integer: FixedWidthInteger>(into value: inout Integer?) -> Bool {
        guard value == nil else { return false }
        let start = position
        var result: Integer = 0
        while let byte = next, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
            let (product, productOverflow) = result.multipliedReportingOverflow(by: 10)
            let (sum, sumOverflow) = product.addingReportingOverflow(Integer(byte - UInt8(ascii: "0")))
            guard !productOverflow, !sumOverflow else { return false }
            result = sum
            position += 1
        }
        let digitCount = position - start
        // A following "." or exponent fails when the caller expects "," or "}".
        guard digitCount > 0, digitCount == 1 || bytes[start] != UInt8(ascii: "0") else { return false }
        value = result
        return true
    }

    mutating func read(into value: inout Double?) -> Bool {
        guard value == nil else { return false }
        let start = position
        var hasOnlyDigits = true
        if next == UInt8(ascii: "-") { position += 1 }
        guard let first = next, first >= UInt8(ascii: "1"), first <= UInt8(ascii: "9") else { return false }
        while let byte = next, byte != UInt8(ascii: ","), byte != UInt8(ascii: "}") {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                break
            case UInt8(ascii: ".") where hasOnlyDigits:
                hasOnlyDigits = false
            default:
                return false
            }
            position += 1
        }
        let digits = UnsafeBufferPointer(rebasing: bytes[start..<position])
        guard digits.last != UInt8(ascii: "."), let result = Double(String(decoding: digits, as: UTF8.self)),
              result.isFinite else {
            return false
        }
        value = result
        return true
    }

    mutating func read(into value: inout [String: [Int]]?) -> Bool {
        guard value == nil, skip("{") else { return false }
        var members: [String: [Int]] = [:]
        if !skip("}") {
            repeat {
                var key: String?
                var integers: [Int] = []
                guard read(into: &key), let key, skip(":"), skip("[") else { return false }
                if !skip("]") {
                    repeat {
                        var integer: Int?
                        guard read(into: &integer), let integer else { return false }
                        integers.append(integer)
                    } while skip(",")
                    guard skip("]") else { return false }
                }
                guard members.updateValue(integers, forKey: key) == nil else { return false }
            } while skip(",")
            guard skip("}") else { return false }
        }
        value = members
        return true
    }

    mutating func read(into value: inout ScanArchiveFileIdentity?) -> Bool {
        guard value == nil else { return false }
        var kind: Int?
        var resourceIdentifier: String?
        var (device, inode, volumeToken): (UInt64?, UInt64?, UInt64?)
        let isComplete = readObject { key, scanner in
            switch key {
            case UInt8(ascii: "k"): scanner.read(into: &kind)
            case UInt8(ascii: "r"): scanner.read(into: &resourceIdentifier)
            case UInt8(ascii: "d"): scanner.read(into: &device)
            case UInt8(ascii: "i"): scanner.read(into: &inode)
            case UInt8(ascii: "v"): scanner.read(into: &volumeToken)
            default: false
            }
        }
        guard isComplete, let kind = kind.flatMap(ScanArchiveFileIdentity.Kind.init) else { return false }
        value = ScanArchiveFileIdentity(
            kind: kind, resourceIdentifier: resourceIdentifier,
            device: device, inode: inode, volumeToken: volumeToken
        )
        return true
    }

    mutating func read(into value: inout ScanArchiveCloneIdentity?) -> Bool {
        guard value == nil else { return false }
        var (device, cloneID): (UInt64?, UInt64?)
        let isComplete = readObject { key, scanner in
            switch key {
            case UInt8(ascii: "d"): scanner.read(into: &device)
            case UInt8(ascii: "c"): scanner.read(into: &cloneID)
            default: false
            }
        }
        guard isComplete, let device, let cloneID else { return false }
        value = ScanArchiveCloneIdentity(CloneIdentity(device: device, cloneID: cloneID))
        return true
    }

    mutating func read(into value: inout ScanArchiveNode?) -> Bool {
        guard value == nil else { return false }
        var fields = ScanArchiveNode.Fields()
        let isComplete = readObject { key, scanner in
            switch key {
            case UInt8(ascii: "i"): scanner.read(into: &fields.id)
            case UInt8(ascii: "p"): scanner.read(into: &fields.path)
            case UInt8(ascii: "n"): scanner.read(into: &fields.name)
            case UInt8(ascii: "d"): scanner.read(into: &fields.isDirectory)
            case UInt8(ascii: "s"): scanner.read(into: &fields.isSymbolicLink)
            case UInt8(ascii: "a"): scanner.read(into: &fields.allocatedSize)
            case UInt8(ascii: "u"): scanner.read(into: &fields.unduplicatedAllocatedSize)
            case UInt8(ascii: "v"): scanner.read(into: &fields.dataAllocatedSize)
            case UInt8(ascii: "l"): scanner.read(into: &fields.logicalSize)
            case UInt8(ascii: "c"): scanner.read(into: &fields.descendantFileCount)
            case UInt8(ascii: "m"): scanner.read(into: &fields.lastModifiedSeconds)
            case UInt8(ascii: "f"): scanner.read(into: &fields.fileIdentity)
            case UInt8(ascii: "k"): scanner.read(into: &fields.linkCount)
            case UInt8(ascii: "o"): scanner.read(into: &fields.cloneIdentity)
            case UInt8(ascii: "h"): scanner.read(into: &fields.mayShareDataBlocks)
            case UInt8(ascii: "g"): scanner.read(into: &fields.isPackage)
            case UInt8(ascii: "r"): scanner.read(into: &fields.isAccessible)
            case UInt8(ascii: "q"): scanner.read(into: &fields.isSelfAccessible)
            case UInt8(ascii: "y"): scanner.read(into: &fields.isSynthetic)
            case UInt8(ascii: "z"): scanner.read(into: &fields.isAutoSummarized)
            default: false
            }
        }
        guard isComplete, let allocatedSize = fields.allocatedSize else { return false }
        value = ScanArchiveNode(fields, allocatedSize: allocatedSize)
        return true
    }
}
