import AppKit
import CoreServices
import CryptoKit
import Foundation
import UniformTypeIdentifiers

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

/// The app a library document opens with. macOS doesn't report whether an app
/// runs what it opens, so before opening, LAD asks it how it sees the staged
/// copy and which app would open it. The copy opens only as the document type
/// its name gives, and only with an app that lists that kind of document as
/// one it views or edits, doesn't declare itself its shell, and isn't one of
/// the apps that run, install, mount or unpack what they open.
enum ProjectLibraryHandler {
    /// Apps that run, install, mount or unpack the files they open, by
    /// lowercased bundle identifier.
    static let refusedApplications: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "com.mitchellh.ghostty",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.automatorinstaller", "com.apple.automator.runner",
        "com.apple.shortcuts", "com.apple.installer", "com.apple.archiveutility", "com.apple.diskimagemounter",
        "com.apple.systempreferences", "com.apple.folderactionssetup", "com.apple.applescriptutility",
        "com.apple.screensaver.engine", "org.python.pythonlauncher", "com.apple.jarlauncher", "com.tcltk.wish",
        "com.codeweavers.crossover", "org.winehq.wine-stable", "org.winehq.wine-devel"
    ]

    /// Declarations so general that listing them says nothing about a kind of document.
    private static let generalTypes: Set<String> = ["public.item", "public.data", "public.content", "public.composite-content"]

    /// What a document must never open as.
    private static let programTypes: [UTType] = [.executable, .script, .sourceCode, .application, .applicationBundle, .bundle,
                                                 .package, .unixExecutable, .archive, .diskImage]

    /// Checks the staged copy as macOS sees it, and returns the app to open
    /// it with. `resolve` asks which app opens a file, without opening it.
    @MainActor
    static func application(for url: URL,
                            resolve: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }) throws -> URL {
        let name = url.lastPathComponent, ext = url.pathExtension.lowercased()
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey,
                                                       .isApplicationKey, .isPackageKey])
        guard let values, values.isRegularFile == true, values.isSymbolicLink != true, values.isExecutable != true,
              values.isApplication != true, values.isPackage != true, let type = values.contentType,
              type == UTType(filenameExtension: ext), !programTypes.contains(where: { type.conforms(to: $0) }) else {
            throw LADError.message("LAD doesn't open “\(name)”: macOS doesn't see it as a document.")
        }
        guard let application = resolve(url) else { throw LADError.message("No app on this Mac opens “\(name)”.") }
        try check(application, opening: type, extension: ext, name: name)
        return application
    }

    /// Refuses an app that runs what it opens, or doesn't list this kind of
    /// document as one it views or edits.
    static func check(_ application: URL, opening type: UTType, extension ext: String, name: String) throws {
        let app = FileManager.default.displayName(atPath: application.path)
        guard let bundle = Bundle(url: application), let identifier = bundle.bundleIdentifier?.lowercased(),
              !refusedApplications.contains(identifier) else {
            throw LADError.message("LAD doesn't open “\(name)” with \(app), which can run or install the files it opens.")
        }
        let documentTypes = bundle.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let roles = documentTypes.compactMap { entry -> String? in
            let types = (entry["LSItemContentTypes"] as? [String] ?? []).filter { !generalTypes.contains($0.lowercased()) }
            let extensions = (entry["CFBundleTypeExtensions"] as? [String] ?? []).map { $0.lowercased() }
            let lists = extensions.contains(ext) || types.contains { declared in
                declared.lowercased() == type.identifier.lowercased() || UTType(declared).map { type.conforms(to: $0) } == true
            }
            return lists ? entry["CFBundleTypeRole"] as? String ?? "Editor" : nil
        }
        if roles.contains("Shell") {
            throw LADError.message("LAD doesn't open “\(name)” with \(app), which runs this kind of file.")
        }
        guard roles.contains(where: { $0 == "Viewer" || $0 == "Editor" }) else {
            throw LADError.message("LAD doesn't open “\(name)” with \(app), which doesn't list it as a document it opens. Choose another app for this kind of file with Get Info in Finder.")
        }
    }
}

/// Library documents open from read-only copies in this user's temporary
/// folder. Each copy is marked as received from elsewhere, so the system's
/// checks for downloaded files apply to it. A copy is in a folder named by
/// its content, under a safe form of its name, so opening a document again
/// shows the same file.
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
        let url = folder.appendingPathComponent(ProjectLibraryPolicy.stagedName(name), isDirectory: false)
        // An earlier copy is reused only while it is still the marked, read-only document.
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == data.count,
           (try? manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o444,
           getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0, (try? Data(contentsOf: url)) == data {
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
