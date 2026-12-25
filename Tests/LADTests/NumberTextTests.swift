import XCTest
@testable import LAD

final class NumberTextTests: XCTestCase {
    /// As people write minus and plus 1234.5 and 12.25, with the marks LAD's
    /// own fields and other programs put around the signs.
    private static let notations: [(locale: String, texts: [(String, Double)])] = [
        ("en_US", [("-1,234.5", -1_234.5), ("+1,234.5", 1_234.5), ("\u{2212}12.25", -12.25)]),
        ("he_IL", [("\u{200E}-1,234.5", -1_234.5), ("\u{200E}+12.25", 12.25), ("12.25\u{200E}", 12.25), ("\u{2067}-12.25\u{2069}", -12.25)]),
        ("ar_EG", [("\u{061C}-١٬٢٣٤٫٥", -1_234.5), ("\u{061C}+١٬٢٣٤٫٥", 1_234.5), ("١٢٫٢٥", 12.25), ("-١٢٫٢٥", -12.25), ("١٢.٢٥", 12.25),
                   ("\u{061C}+1٢٫٢5", 12.25)]),
        ("fa_IR", [("\u{200E}\u{2212}۱٬۲۳۴٫۵", -1_234.5), ("\u{200E}+۱۲٫۲۵", 12.25), ("-۱۲.۲۵", -12.25)]),
        ("de_DE", [("-1.234,5", -1_234.5), ("+1.234,5", 1_234.5), ("+12,25", 12.25)]),
        ("fr_FR", [("-1\u{202F}234,5", -1_234.5), ("+1\u{202F}234,5", 1_234.5), ("1 234,5", 1_234.5), ("1\u{00A0}234,5", 1_234.5), ("+12,25", 12.25)]),
        ("de_CH", [("-1’234.5", -1_234.5), ("+1'234.5", 1_234.5), ("+12.25", 12.25)]),
        ("sv_SE", [("\u{2212}1\u{00A0}234,5", -1_234.5), ("+12,25", 12.25)])]

    func testNumbersInTheUsersNotationAndInPlainDecimals() {
        for (identifier, texts) in Self.notations {
            let locale = Locale(identifier: identifier)
            let plain = [("-12.25", -12.25), ("+12.25", 12.25), (" 12.25 ", 12.25), ("1234.5", 1_234.5), ("-7", -7), ("+7", 7), (".5", 0.5), ("1e3", 1_000)]
            for (text, value) in texts + plain {
                XCTAssertEqual(NumberText.value(text, locale: locale), value, "\(identifier) \(text)")
                XCTAssertEqual(AssemblyMotionControls.position(from: text + " mm", unit: "mm", locale: locale), value, "\(identifier) \(text)")
                XCTAssertEqual(PartMaterialPicker.density(from: text, locale: locale), value, "\(identifier) \(text)")
            }
        }
    }

    func testTextThatIsNotANumber() {
        for identifier in Self.notations.map(\.locale) {
            for text in ["", " ", "-", "+", "+-5", "-+5", "++5", "--5", "\u{200E}", "abc", "5o", "1.2.3", "²", "½", "五"] {
                XCTAssertNil(NumberText.value(text, locale: Locale(identifier: identifier)), "\(identifier) \(text)")
            }
        }
        // A comma is neither a decimal point here nor between thousands.
        XCTAssertNil(NumberText.value("1,5", locale: Locale(identifier: "en_US")))
        XCTAssertNil(NumberText.value("1,234.5", locale: Locale(identifier: "de_DE")))
    }

    func testAPortAndAnOpacityInTheUsersDigits() {
        for (identifier, port, percent) in [("en_US", "8765", "40%"), ("ar_EG", "٨٧٦٥", "٤٠٪"), ("fa_IR", "۸۷۶۵", "۴۰٪"), ("he_IL", "\u{200E}8765", "40%\u{200E}")] {
            let locale = Locale(identifier: identifier)
            XCTAssertEqual(Int(NumberText.plain(port, locale: locale)), 8_765, identifier)
            XCTAssertEqual(PartColorPicker.opacity(fromPercent: percent, locale: locale), 0.4, identifier)
            XCTAssertEqual(PartColorPicker.opacity(fromPercent: "40%", locale: locale), 0.4, identifier)
        }
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: "39,6 %", locale: Locale(identifier: "de_DE")), 0.4)
        XCTAssertNil(Int(NumberText.plain("8.765", locale: Locale(identifier: "de_DE"))))
    }
}
