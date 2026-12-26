import Darwin
import Foundation

/// Rejects duplicate discoveries. Two paths are equal if their folders and their names
/// are, because canonical equivalence never involves a "/". So this hashes and keeps
/// names only, plus the path of each folder.
/// Parent keys are hints: unexpected paths look their folder up by its path.
nonisolated struct ScanPathIndex {
    private struct Key: Hashable {
        let folder: Int
        let name: String
    }

    private enum Parent {
        case pending(String)
        case indexed(folder: Int, path: String)
    }

    private static let noFolder = -1

    private var keys: Set<Key> = []
    /// Numbers of folders by their path without a final "/".
    private var folders: [String: Int] = [:]
    private var parents: [Int: Parent] = [:]

    /// Pass the string that already holds the name, if there is one, to share it.
    @inline(__always)
    mutating func insert(
        path: String,
        name: String? = nil,
        parentKey: Int,
        scanKey: Int,
        mayHaveChildren: Bool
    ) -> Bool {
        guard keys.insert(key(for: path, name: name, parentKey: parentKey)).inserted else { return false }
        if mayHaveChildren {
            parents[scanKey] = .pending(path)
        }
        return true
    }

    private mutating func key(for path: String, name: String?, parentKey: Int) -> Key {
        if let parent = indexedParent(for: parentKey),
           let childName = Self.name(of: path, below: parent.path, expected: name) {
            return Key(folder: parent.folder, name: childName)
        }
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else {
            return Key(folder: Self.noFolder, name: path)
        }
        return Key(
            folder: folder(at: String(decoding: path.utf8[..<slash], as: UTF8.self)),
            name: String(decoding: path.utf8[path.utf8.index(after: slash)...], as: UTF8.self)
        )
    }

    private mutating func indexedParent(for scanKey: Int) -> (folder: Int, path: String)? {
        switch parents[scanKey] {
        case nil:
            return nil
        case .indexed(let folder, let path):
            return (folder, path)
        case .pending(let path):
            let folder = folder(
                at: path.utf8.last == UInt8(ascii: "/") ? String(decoding: path.utf8.dropLast(), as: UTF8.self) : path
            )
            parents[scanKey] = .indexed(folder: folder, path: path)
            return (folder, path)
        }
    }

    private mutating func folder(at path: String) -> Int {
        if let existing = folders[path] { return existing }
        let folder = folders.count
        folders[path] = folder
        return folder
    }

    /// The name if `path` has exactly the bytes of `parentPath`, a "/", and a name.
    private static func name(of path: String, below parentPath: String, expected: String?) -> String? {
        var (path, parentPath) = (path, parentPath)
        return path.withUTF8 { path in
            parentPath.withUTF8 { parentPath in
                let prefixCount = parentPath.last == UInt8(ascii: "/") ? parentPath.count - 1 : parentPath.count
                guard path.count > prefixCount, path[prefixCount] == UInt8(ascii: "/"),
                      prefixCount == 0 || memcmp(path.baseAddress!, parentPath.baseAddress!, prefixCount) == 0 else {
                    return nil
                }
                let name = UnsafeBufferPointer(rebasing: path[(prefixCount + 1)...])
                guard !name.contains(UInt8(ascii: "/")) else { return nil }
                if var expected, expected.withUTF8({ $0.elementsEqual(name) }) { return expected }
                return String(decoding: name, as: UTF8.self)
            }
        }
    }
}
