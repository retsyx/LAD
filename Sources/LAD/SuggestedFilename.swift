import Foundation

/// The filenames LAD suggests for designs, parts and exports. They keep their
/// punctuation, since "2.5 mm" is not "25 mm".
enum SuggestedFilename {
    /// What no filename holds.
    static let unsafe = CharacterSet.controlCharacters.subtracting(joiners).union(CharacterSet(charactersIn: "/:"))
    /// They count as control characters, but hold an emoji or a word together.
    private static let joiners = CharacterSet(charactersIn: "\u{200C}\u{200D}").union(CharacterSet(charactersIn: "\u{E0020}"..."\u{E007F}"))

    /// A name as a filename without its extension, also when the name itself
    /// ends in one, as in an imported "Lid.step".
    static func stem(_ name: String, dropping extensions: [String] = [".step", ".stp", ".dxf", ".lad"],
                     suffix: String = "", fallback: String = "Design") -> String {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200C}\u{200D}"))
        var stem = name.precomposedStringWithCanonicalMapping.unicodeScalars
            .map { unsafe.contains($0) ? " " : String($0) }.joined().trimmingCharacters(in: edges)
        if let known = extensions.first(where: stem.lowercased().hasSuffix) { stem.removeLast(known.count) }
        if stem.range(of: #"^\.[0-9]"#, options: .regularExpression) != nil { stem = "0" + stem }
        // Leading dots hide files in Finder; all-dot names must not become paths.
        let hiddenPrefix = edges.union(CharacterSet(charactersIn: "."))
        while let first = stem.unicodeScalars.first, hiddenPrefix.contains(first) { stem.removeFirst() }
        // Leave room for a collision suffix and extension within APFS's limit.
        while !stem.isEmpty, stem.utf8.count + suffix.utf8.count > 220 { stem.removeLast() }
        stem = stem.trimmingCharacters(in: edges)
        return (stem.isEmpty ? fallback : stem) + suffix
    }
}
