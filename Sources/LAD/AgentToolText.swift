import Foundation

/// The texts agents pass to LAD's tools. A refusal says what is wrong with one,
/// so that the agent can correct it.
enum AgentToolText {
    /// One line, such as an ID, a path or the operation a user is asked to allow.
    static func line(_ value: Any, named name: String) throws -> String {
        let text = try string(value, named: name)
        guard !text.isEmpty else { throw LADError.message("‘\(name)’ is empty.") }
        try check(text, named: name, refusing: NameText.refused, hint: " Write it on one line without such characters.")
        let bytes = text.utf8.count
        guard bytes <= 8_192 else {
            throw LADError.message("‘\(name)’ takes \(bytes.formatted(count)) bytes of UTF-8, and at most 8,192 fit.")
        }
        return text
    }

    /// One line of at most `maximum` characters, without the space around it.
    static func line(_ value: Any, named name: String, maximum: Int) throws -> String {
        let text = try line(value, named: name).trimmingCharacters(in: .whitespacesAndNewlines)
        try limit(text, named: name, length: text.unicodeScalars.count, to: maximum)
        return text
    }

    /// Text over any number of lines, without the space around it and with
    /// every kind of line break as "\n".
    static func lines(_ value: Any, named name: String, maximum: Int) throws -> String {
        let text = try string(value, named: name).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        try check(text, named: name, refusing: NameText.refused.subtracting(["\n"]), hint: " Leave such characters out; line breaks are fine.")
        // Counted as the tools' schemas count.
        try limit(text, named: name, length: text.unicodeScalars.count, to: maximum)
        return text
    }

    static func limit(_ text: String, named name: String, length: Int, to maximum: Int) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LADError.message("‘\(name)’ is empty.") }
        guard length <= maximum else {
            throw LADError.message("‘\(name)’ has \(length.formatted(count)) characters, and at most \(maximum.formatted(count)) fit.")
        }
    }

    static func string(_ value: Any, named name: String) throws -> String {
        guard let text = value as? String else { throw LADError.message("‘\(name)’ must be text.") }
        return text
    }

    /// Names the first refused character and what comes before it on its line.
    static func check(_ text: String, named name: String, refusing refused: CharacterSet, hint: String = "") throws {
        let scalars = text.unicodeScalars
        guard let index = scalars.firstIndex(where: refused.contains) else { return }
        let character = scalars[index]
        let kind = CharacterSet.newlines.contains(character) ? "a line break"
            : character == "\t" ? "a tab" : "the control character U+" + String(format: "%04X", character.value)
        let before = String(String.UnicodeScalarView(scalars[..<index].suffix(20))).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
        let place = !before.isEmpty ? "after “\(before)”" : index == scalars.startIndex ? "at its start" : "at the start of a line"
        throw LADError.message("‘\(name)’ holds \(kind) \(place).\(hint)")
    }

    private static let count = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "en_US"))
}
