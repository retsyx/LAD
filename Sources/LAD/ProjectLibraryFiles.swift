import CoreServices
import CryptoKit
import Foundation

/// The live library of the design an agent task works on. Reads and edits
/// fail once that design closes or another design replaces it in its window.
@MainActor
struct ProjectLibraryConnection {
    let library: @MainActor () throws -> ProjectLibrary
    /// Publishes an edited copy of `library()`'s value.
    let update: @MainActor (ProjectLibrary) throws -> Void
}

/// The user's files, and folders with the files in them, read to add to a
/// library, with the reasons any were refused. Reading never follows links
/// or aliases, and never enters packages such as apps.
struct ProjectLibraryImport: Sendable {
    struct Document: Sendable {
        /// Folder names from an added folder down to the document's folder.
        var folders: [String]
        var name: String
        var data: Data
        var sha256: String
    }

    /// Each added folder and the folders inside it, as folder names from the
    /// added folder down, parents before their contents.
    var folders: [[String]] = []
    var documents: [Document] = []
    var refusals: [String] = []

    static func read(_ urls: [URL]) -> ProjectLibraryImport {
        var result = ProjectLibraryImport(), total = 0
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey, .isRegularFileKey, .fileSizeKey]
        func visit(_ url: URL, folders: [String]) {
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                result.refusals.append("“\(name)” could not be read.")
                return
            }
            if values.isSymbolicLink == true || values.isAliasFile == true {
                result.refusals.append("“\(name)” is an alias or link. Add the original instead.")
                return
            }
            if values.isDirectory == true {
                if values.isPackage == true {
                    do {
                        try ProjectLibraryPolicy.validateDocumentName(name)
                        result.refusals.append("“\(name)” is a package of files. Save it as a single file to add it.")
                    } catch { result.refusals.append(error.localizedDescription) }
                    return
                }
                do { try ProjectLibraryPolicy.validateName(name) } catch {
                    result.refusals.append(error.localizedDescription)
                    return
                }
                guard folders.count < ProjectLibrary.maximumDepth else {
                    result.refusals.append("“\(name)” is nested too deeply for the library.")
                    return
                }
                let path = folders + [name]
                result.folders.append(path)
                guard let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                                                  options: [.skipsHiddenFiles]) else {
                    result.refusals.append("The contents of “\(name)” could not be read.")
                    return
                }
                for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    visit(child, folders: path)
                }
                return
            }
            guard values.isRegularFile == true else {
                result.refusals.append("“\(name)” is not a document.")
                return
            }
            do {
                // Refuse by name and size before reading any bytes.
                try ProjectLibraryPolicy.validateDocumentName(name)
                let size = values.fileSize ?? 0
                guard size <= ProjectLibrary.maximumDocumentBytes else {
                    throw LADError.message("“\(name)” is larger than the library's \(ProjectLibrary.maximumDocumentBytes / 1_000_000) MB document limit.")
                }
                guard size <= ProjectLibrary.maximumTotalBytes - total else {
                    throw LADError.message("The library holds at most \(ProjectLibrary.maximumTotalBytes / 1_000_000) MB of documents.")
                }
                let data = try Data(contentsOf: url)
                try ProjectLibraryPolicy.validateDocument(name: name, data: data)
                total += data.count
                result.documents.append(Document(folders: folders, name: name, data: data, sha256: SHA256.hexDigest(data)))
            } catch let error as LADError {
                result.refusals.append(error.localizedDescription)
            } catch {
                result.refusals.append("“\(name)” could not be read.")
            }
        }
        for url in urls { visit(url.standardizedFileURL, folders: []) }
        return result
    }
}

/// Library documents open from read-only copies in this user's temporary
/// folder. Each copy is marked as received from elsewhere, so the system's
/// checks for downloaded files apply to it. A copy is named by its content,
/// so opening a document again shows the same file.
enum ProjectLibraryOpening {
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("LAD Library", isDirectory: true) }

    /// Writes, or reuses, the copy an app opens. A design can come from
    /// anyone, so the document is checked again here.
    static func stagedCopy(name: String, data: Data, sha256: String) throws -> URL {
        try ProjectLibraryPolicy.validateDocument(name: name, data: data)
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LADError.message("“\(name)” has an invalid identity.")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = root.appendingPathComponent(sha256, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name, isDirectory: false)
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == data.count,
           (try? manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o444 {
            return url
        }
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString)", isDirectory: false)
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw LADError.message("“\(name)” could not be prepared for opening.")
        }
        do {
            var values = URLResourceValues()
            values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "LAD",
                                           kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
            var marked = temporary
            try marked.setResourceValues(values)
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: temporary.path)
            // An earlier copy, or anything else at its path, is replaced.
            if (try? manager.attributesOfItem(atPath: url.path)) != nil { try manager.removeItem(at: url) }
            try manager.moveItem(at: temporary, to: url)
        } catch {
            try? manager.removeItem(at: temporary)
            throw LADError.message("“\(name)” could not be prepared for opening.")
        }
        return url
    }
}
