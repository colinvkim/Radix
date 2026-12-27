import Testing
@testable import RadixCore

struct RollingDigitsTests {
    @Test func numbersKeepTheirPlacesWhenTheyGainADigit() {
        let short = positions(["9", "9", " files, ", "8", " folders"])
        let long = positions(["1", "0", "0", " files, ", "1", "2", " folders"])

        #expect(Array(long[1...3]) == Array(short[0...2]))
        #expect(Array(long[5...]) == Array(short[3...]))
    }

    @Test func groupingSeparatorsBelongToTheirNumber() {
        let short = positions(["9", "8", "7", " files"])
        let long = positions(["1", ",", "2", "3", "4", " files"])

        #expect(Array(long[2...]) == short)
        #expect(Set(long).count == long.count)
    }

    @Test func percentageKeepsItsPlacesWhenAWordAppearsBeforeIt() {
        #expect(positions(["Finishing ", "9", "5", "%"]).suffix(3) == positions(["9", "4", "%"])[...])
    }

    @Test(arguments: [("7", true), ("٧", true), ("७", true), (",", false), ("½", false), ("七", false), ("個", false), ("12", false)])
    func recognizesDecimalDigits(character: String, isDigit: Bool) {
        #expect(RollingDigits.isDigit(character) == isDigit)
    }

    private func positions(_ pieces: [String]) -> [RollingDigits.Position] {
        RollingDigits.positions(of: pieces)
    }
}
