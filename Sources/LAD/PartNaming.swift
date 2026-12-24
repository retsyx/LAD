import Foundation

/// The rule for names and IDs of parts and joints, which the worker applies
/// while it builds (`assembly_name` and `assembly_id` in assembly_motion.py).
/// Both are tested against Engine/tests/part-name-cases.json.
enum PartNaming {
    static let maximumNameCharacters = 160
    static let maximumIDBytes = 1_024

    static func isName(_ name: String) -> Bool {
        !NameText.isBlank(name) && !NameText.holdsRefusedCharacters(name) && !isTooLong(name)
    }

    static func isID(_ id: String) -> Bool {
        !NameText.isBlank(id) && !NameText.holdsRefusedCharacters(id) &&
            (id.utf8.count <= maximumIDBytes || id.precomposedStringWithCanonicalMapping.utf8.count <= maximumIDBytes)
    }

    static func isTooLong(_ name: String) -> Bool {
        name.utf8.count > maximumNameCharacters &&
            name.precomposedStringWithCanonicalMapping.unicodeScalars.count > maximumNameCharacters
    }
}
