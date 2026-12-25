import Foundation

/// Required pre-existing reference geometry, including faithful source-format
/// conversions of user-provided source files into supported geometry formats.
/// These are recipe inputs, never LAD's regenerable preview or native caches.
struct CADInputAsset: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var name: String
    var format: String
    var data: Data

    static let supportedFormats: Set<String> = ["step", "stp", "brep", "stl", "obj"]
    static let maximumNameBytes = 256

    /// What keeps a design with an input of this name from being saved, or nil.
    static func nameProblem(_ name: String) -> String? { NameText.filenameProblem(name, maximumBytes: maximumNameBytes) }

    /// The name of an input from this file. File systems accept names that a
    /// design does not: longer ones, and those with a backslash.
    static func name(ofFile url: URL) -> String {
        let name = url.lastPathComponent
        guard nameProblem(name) != nil else { return name }
        let plain = String(String.UnicodeScalarView(name.unicodeScalars.map { $0 == "\\" ? "-" : $0 }))
        return SuggestedFilename.stem(plain, dropping: ["." + url.pathExtension.lowercased()], fallback: "Input") + "." + url.pathExtension
    }
}
