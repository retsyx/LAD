import Foundation

/// The numbers people type into fields, in their own notation or in plain
/// decimals.
enum NumberText {
    /// The number a text gives, with or without separators between thousands.
    static func value(_ text: String, locale: Locale) -> Double? {
        let plain = plain(text, locale: locale)
        // The formatter reads no plus sign, which some notations write.
        var number = withoutDirectionMarks(text)
        if plain.hasPrefix("+"), !plain.hasPrefix("+-") { number.removeFirst() }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        return formatter.number(from: number)?.doubleValue ?? Double(plain)
    }

    /// A text with the digits, signs and decimal point `Double` and `Int` read
    /// in place of the user's own. Notations written from right to left also
    /// put invisible direction marks around their signs.
    static func plain(_ text: String, locale: Locale) -> String {
        withoutDirectionMarks(text).unicodeScalars.reduce(into: "") { plain, scalar in
            switch scalar {
            case "\u{2212}": plain += "-"
            case "\u{066B}": plain += "."
            case _ where scalar.properties.generalCategory == .decimalNumber:
                plain += scalar.properties.numericValue.map { String(Int($0)) } ?? String(scalar)
            default: plain.unicodeScalars.append(scalar)
            }
        }.replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
    }

    private static func withoutDirectionMarks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isBidiControl }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
