import Foundation

/// The characters of the names people and agents give to designs, parts,
/// versions, materials and files.
enum NameText {
    /// The joiners of Persian and Indic words and of emoji, direction marks,
    /// and the tags of some flags.
    static let formats = CharacterSet(charactersIn: "\u{200C}\u{200D}\u{200E}\u{200F}\u{061C}")
        .union(CharacterSet(charactersIn: "\u{E0020}"..."\u{E007F}"))
    /// Control and format characters could hide in a name, reorder it or break
    /// its line. Ordinary text needs a few of them.
    static let refused = CharacterSet.controlCharacters.union(.newlines).subtracting(formats)
    /// What shows nothing on its own.
    static let blank = CharacterSet.whitespacesAndNewlines.union(formats)

    static func holdsRefusedCharacters(_ text: String) -> Bool { text.unicodeScalars.contains(where: refused.contains) }

    static func isBlank(_ text: String) -> Bool { text.unicodeScalars.allSatisfy(blank.contains) }

    /// Whether a filename holds any of these characters. As a Character, a
    /// slash with a combining mark or a joiner after it is no longer a slash,
    /// but the file system still finds one.
    static func contains(_ characters: Set<Unicode.Scalar>, in name: String) -> Bool {
        name.unicodeScalars.contains(where: characters.contains)
    }

    /// Whether a text names a file, without a folder.
    static func isFilename(_ name: String, maximumBytes: Int) -> Bool { filenameProblem(name, maximumBytes: maximumBytes) == nil }

    /// What keeps a text from naming a file, without a folder, or nil.
    static func filenameProblem(_ name: String, maximumBytes: Int) -> String? {
        if isBlank(name) { return "is blank" }
        if name == "." || name == ".." { return "names a folder" }
        if contains(["/"], in: name) { return "holds a slash" }
        if contains(["\\"], in: name) { return "holds a backslash" }
        if holdsRefusedCharacters(name) { return "holds a line break or another control character" }
        let bytes = name.utf8.count
        return bytes > maximumBytes ? "takes \(bytes) bytes of UTF-8" : nil
    }
}
