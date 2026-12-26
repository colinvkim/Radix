import Foundation

/// Pairs the digits of a line of text with those of the line that replaces it.
nonisolated enum RollingDigits {
    /// A place in a line, counted from the end so that a number can gain a digit without moving the others.
    struct Position: Hashable, Sendable {
        let number: Int
        let place: Int
    }

    static func isDigit(_ character: String) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first?.properties.numericType == .decimal
    }

    /// Positions for the pieces of a line in visual order, where a piece is one digit or the text between two
    /// digits. A single character between digits, such as a grouping separator, belongs to the number.
    static func positions(of pieces: [String]) -> [Position] {
        var positions: [Position] = []
        var number = 0
        var place = 0
        for piece in pieces.reversed() {
            if piece.count > 1 {
                number += 1
                place = 0
            }
            positions.append(Position(number: number, place: place))
            place += 1
        }
        return positions.reversed()
    }
}
