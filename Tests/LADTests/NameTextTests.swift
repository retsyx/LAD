import Foundation
import XCTest
@testable import LAD

/// What the names of designs, versions, materials and files can hold.
final class NameTextTests: XCTestCase {
    /// The control and format characters, and the line and paragraph
    /// separators, of Unicode 16.0's DerivedGeneralCategory.txt.
    private static let formats: [ClosedRange<UInt32>] = [
        0x0000...0x001F, 0x007F...0x009F, 0x00AD...0x00AD, 0x0600...0x0605, 0x061C...0x061C, 0x06DD...0x06DD, 0x070F...0x070F,
        0x0890...0x0891, 0x08E2...0x08E2, 0x180E...0x180E, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064, 0x2066...0x206F,
        0xFEFF...0xFEFF, 0xFFF9...0xFFFB, 0x110BD...0x110BD, 0x110CD...0x110CD, 0x13430...0x1343F, 0x1BCA0...0x1BCA3,
        0x1D173...0x1D17A, 0xE0001...0xE0001, 0xE0020...0xE007F]
    /// Joiners, direction marks and the tags of flags, which ordinary text needs.
    private static let needed: [ClosedRange<UInt32>] = [0x061C...0x061C, 0x200C...0x200F, 0xE0020...0xE007F]

    func testNamesHoldTheFormatCharactersOrdinaryTextNeedsAndNoOthers() throws {
        func characters(_ ranges: [ClosedRange<UInt32>]) -> Set<Unicode.Scalar> { Set(ranges.joined().compactMap(Unicode.Scalar.init)) }
        let accepted = characters(Self.needed), refused = characters(Self.formats).subtracting(accepted)
        let every = (UInt32(0)...0x10FFFF).compactMap(Unicode.Scalar.init)
        XCTAssertEqual(Set(every.filter(NameText.refused.contains)), refused)
        for character in refused {
            let name = "a\(character)b"
            XCTAssertThrowsError(try ProjectNaming.userName(name), name.debugDescription)
            XCTAssertThrowsError(try ProjectRevisionNaming.userName(name), name.debugDescription)
            XCTAssertThrowsError(try PartMaterial.validatedName(name), name.debugDescription)
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateName(name), name.debugDescription)
            XCTAssertFalse(NameText.isFilename(name, maximumBytes: 256), name.debugDescription)
            XCTAssertEqual(SuggestedFilename.stem(name), "a b", name.debugDescription)
        }
        for character in accepted {
            let name = "a\(character)b"
            XCTAssertEqual(Array(try ProjectNaming.userName(name).utf8), Array(name.utf8))
            XCTAssertNoThrow(try ProjectNaming.validateSavedName(name))
            XCTAssertEqual(try ProjectRevisionNaming.userName(name), name)
            XCTAssertEqual(try PartMaterial.validatedName(name), name)
            XCTAssertNoThrow(try ProjectLibraryPolicy.validateName(name))
            XCTAssertTrue(NameText.isFilename(name, maximumBytes: 256))
            XCTAssertEqual(Array(SuggestedFilename.stem(name).utf8), Array(name.utf8))
        }
    }

    /// A mark or a joiner after a slash makes them one Character, but the
    /// file system still finds the slash.
    func testNamesHideNoSlashAndNoLeadingPeriodAndAreVisible() {
        for mark in ["\u{301}", "\u{200D}", "\u{FE0F}"] {
            for name in ["a/\(mark)b", ".\(mark)b", "a:\(mark)b"] {
                XCTAssertThrowsError(try ProjectNaming.userName(name), name.debugDescription)
                XCTAssertThrowsError(try ProjectLibraryPolicy.validateName(name), name.debugDescription)
            }
            for name in ["a/\(mark)b.step", "..\\\(mark)b.step"] {
                XCTAssertFalse(NameText.isFilename(name, maximumBytes: 256), name.debugDescription)
            }
        }
        for name in ["\u{200D}", " \u{200F} ", "\u{200E}\u{200C}"] {
            XCTAssertThrowsError(try ProjectNaming.userName(name)) { XCTAssertEqual($0.localizedDescription, "Enter a design name.") }
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateName(name), name.debugDescription)
            XCTAssertThrowsError(try PartMaterial.validatedName(name)) { XCTAssertEqual($0.localizedDescription, "Enter a material name.") }
            XCTAssertNil(try ProjectRevisionNaming.userName(name), "The version keeps its number.")
            XCTAssertThrowsError(try ProjectRevisionNaming.validateSavedName(name), name.debugDescription)
            XCTAssertEqual(SuggestedFilename.stem(name), "Design")
        }
    }
}
