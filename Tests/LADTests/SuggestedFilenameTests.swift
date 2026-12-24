import XCTest
@testable import LAD

final class SuggestedFilenameTests: XCTestCase {
    func testNamesKeepTheirPunctuationAndStayWhole() {
        for (name, expected) in [
            ("Bracket 2.5mm", "Bracket 2.5mm"), ("Bracket v2.1 [USB-C], “rev #3” + 50% & more!", "Bracket v2.1 [USB-C], “rev #3” + 50% & more!"),
            ("a/b:c\nd\0e", "a b c d e"), ("Rev 2.", "Rev 2."), (" Lid ", "Lid"),
            (".5 mm", "0.5 mm"), (".hidden", "hidden"), ("... ..", "Design"), ("", "Design"), (" / ", "Design"), ("\u{200D}", "Design"), (".step", "Design"),
            ("Lid.STEP", "Lid"), ("Lid.stp", "Lid"), ("Plate.dxf", "Plate"), ("Case.lad", "Case"), ("Lid.step 2", "Lid.step 2"),
            // Joined emoji stay one, as does a flag made of tags.
            ("👩‍🔧 jig 🏴󠁧󠁢󠁳󠁣󠁴󠁿", "👩‍🔧 jig 🏴󠁧󠁢󠁳󠁣󠁴󠁿"), ("نمی\u{200C}خواهم", "نمی\u{200C}خواهم"),
            // Direction marks order a name that ends in punctuation.
            ("בורג (M3)\u{200F}", "בורג (M3)\u{200F}"), ("\u{200F}", "Design"), ("Lid\u{2028}Top", "Lid Top"),
        ] {
            XCTAssertEqual(Array(SuggestedFilename.stem(name).utf8), Array(expected.utf8), "\(name): \(SuggestedFilename.stem(name))")
        }
        XCTAssertEqual(SuggestedFilename.stem("Lid.step", dropping: [".lad"], suffix: " copy"), "Lid.step copy")
        XCTAssertEqual(SuggestedFilename.stem("/", suffix: " copy", fallback: "Part"), "Part copy")
    }

    /// Up to 255 bytes with an extension and a number, and never half a character.
    func testLongNamesAreCutBetweenCharactersAndKeepTheirSuffix() {
        for character in ["n", "é", "e\u{301}\u{302}", "한", "🧩", "👩‍🔧", "🏴󠁧󠁢󠁳󠁣󠁴󠁿"] {
            for suffix in ["", " copy", " selected parts"] {
                let stem = SuggestedFilename.stem(String(repeating: character, count: 300), suffix: suffix)
                XCTAssertTrue(stem.hasSuffix(suffix))
                XCTAssertLessThanOrEqual(stem.utf8.count, 220)
                XCTAssertGreaterThan(stem.utf8.count, 220 - character.utf8.count - 1)
                XCTAssertEqual(Set(stem.dropLast(suffix.count)), [Character(character)], suffix)
            }
        }
    }
}
