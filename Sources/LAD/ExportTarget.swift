import Darwin
import Foundation

/// Where an export may go. The save panel asks the user only whether to
/// replace "a file or folder", and a design is a folder too.
enum ExportTarget {
    struct Refusal: LocalizedError, CustomNSError {
        var errorDescription: String?
        /// Save panels run in another process, which gets only what is in here.
        var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
    }

    static func check(_ url: URL, asFolder: Bool) throws {
        var information = stat()
        let reason: String
        if url.pathExtension.lowercased() == "lad" { reason = "is the name of a design." }
        else if lstat(url.path, &information) != 0 || information.st_mode & S_IFMT != S_IFDIR { return }
        else if !asFolder { reason = "is a folder." }
        else if holdsOnlySTEPFiles(url) { return }
        else { reason = "contains other files." }
        throw Refusal(errorDescription: "“\(url.lastPathComponent)” \(reason) Choose another name for the export.")
    }

    /// Whether replacing a folder loses only STEP files, as in an earlier export.
    private static func holdsOnlySTEPFiles(_ folder: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]
        var isReadable = true
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                         errorHandler: { _, _ in isReadable = false; return false }) else { return false }
        for case let item as URL in items {
            // Finder and some drives add files of their own.
            if item.lastPathComponent == ".DS_Store" || item.lastPathComponent.hasPrefix("._") { continue }
            guard let values = try? item.resourceValues(forKeys: keys),
                  values.isDirectory == true || values.isRegularFile == true && item.pathExtension.lowercased() == "step" else { return false }
        }
        return isReadable
    }
}
