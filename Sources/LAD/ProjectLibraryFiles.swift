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
    /// Sets aside room in the design for files the task's result will bring,
    /// their sizes by the hashes of their content, and gives back that of
    /// others. Changes nothing when the design has no such room.
    var reserveFiles: @MainActor (_ added: [String: Int], _ removed: [String]) throws -> Void = { _, _ in }
}

/// The user's files, and folders with the files in them, read to add to a
/// library, with the reasons any were refused. Reading never follows links
/// or aliases, and never enters packages such as apps.
struct ProjectLibraryImport: Sendable {
    struct Document: Sendable {
        /// Folder names from an added folder down to the document's folder.
        var folders: [String]
        /// Checked and hashed while reading, away from the main actor.
        var document: ProjectLibraryDocument
        var name: String { document.name }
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
                do { try ProjectLibraryPolicy.validateFolderName(name) } catch {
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
                let document = try ProjectLibraryDocument(name: name, data: data)
                total += data.count
                result.documents.append(Document(folders: folders, document: document))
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

    /// Checks the staged copy of the document `name` as macOS sees it, and
    /// returns the app to open it with: the chosen one, or the one macOS
    /// would use, which `resolve` asks for without opening anything.
    @MainActor
    static func application(for url: URL, named name: String, choosing chosen: URL? = nil,
                            resolve: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }) throws -> URL {
        let ext = url.pathExtension.lowercased()
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey,
                                                       .isApplicationKey, .isPackageKey])
        guard let values, values.isRegularFile == true, values.isSymbolicLink != true, values.isExecutable != true,
              values.isApplication != true, values.isPackage != true, let type = values.contentType,
              type == UTType(filenameExtension: ext), !programTypes.contains(where: { type.conforms(to: $0) }) else {
            throw LADError.message("LAD doesn't open “\(name)”: macOS doesn't see it as a document.")
        }
        guard let application = chosen ?? resolve(url) else {
            throw LADError.message("No app on this Mac opens “\(name)”. Choose one with Open With, or set one for this kind of file with Get Info in Finder.")
        }
        try check(application, opening: type, extension: ext, name: name)
        return application
    }

    /// The apps that may open documents with these names, the default first
    /// when they share one, and then in name order.
    @MainActor
    static func applications(forDocumentsNamed names: [String]) -> (applications: [URL], defaultApplication: URL?) {
        var allowed: [URL]?, defaults = Set<URL>()
        for name in names {
            let ext = (name as NSString).pathExtension.lowercased()
            guard let type = UTType(filenameExtension: ext) else { return ([], nil) }
            var identifiers = Set<String>()
            let candidates = NSWorkspace.shared.urlsForApplications(toOpen: type).filter { application in
                // The same app can be installed in several places.
                guard let identifier = Bundle(url: application)?.bundleIdentifier, identifiers.insert(identifier).inserted else { return false }
                return (try? check(application, opening: type, extension: ext, name: name)) != nil
            }.map(\.standardizedFileURL)
            allowed = allowed.map { earlier in earlier.filter(candidates.contains) } ?? candidates
            defaults.insert(NSWorkspace.shared.urlForApplication(toOpen: type)?.standardizedFileURL ?? URL(fileURLWithPath: "/"))
        }
        let applications = allowed ?? []
        let defaultApplication = defaults.count == 1 ? defaults.first.flatMap { applications.contains($0) ? $0 : nil } : nil
        let others = applications.filter { $0 != defaultApplication }.sorted {
            FileManager.default.displayName(atPath: $0.path).localizedStandardCompare(FileManager.default.displayName(atPath: $1.path)) == .orderedAscending
        }
        return ((defaultApplication.map { [$0] } ?? []) + others, defaultApplication)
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
            throw LADError.message("LAD doesn't open “\(name)” with \(app), which doesn't list it as a document it opens. Choose another app with Open With, or for this kind of file with Get Info in Finder.")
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
    private static let staging = NSLock()

    /// Writes, or reuses, the copy an app opens. A design can come from
    /// anyone, so the document is checked again here.
    static func stagedCopy(name: String, data: Data, sha256: String) throws -> URL {
        try ProjectLibraryPolicy.validateDocument(name: name, data: data)
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LADError.message("“\(name)” has an invalid identity.")
        }
        // One copy at a time: two opens of the same document share its path.
        staging.lock()
        defer { staging.unlock() }
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = root.appendingPathComponent(sha256, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(ProjectLibraryPolicy.fileName(name), isDirectory: false)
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
            try markReceived(temporary)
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

    /// Marks a file as received from elsewhere, as a download is.
    static func markReceived(_ url: URL) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "LAD",
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var marked = url
        try marked.setResourceValues(values)
    }
}

/// A library item as files, for dragging a copy out of the library: a
/// document, or a folder with everything in it, under safe file names.
struct ProjectLibraryExport: Sendable {
    var fileName: String
    /// A document's bytes; nil for a folder.
    var data: Data?
    var children: [ProjectLibraryExport] = []

    init?(_ id: UUID, in library: ProjectLibrary) {
        guard let item = library.item(id) else { return nil }
        self.init(item, children: library.childrenByFolder())
    }

    private init(_ item: ProjectLibraryItem, children: [UUID?: [ProjectLibraryItem]]) {
        fileName = ProjectLibraryPolicy.fileName(item.name, isFolder: item.isFolder)
        data = item.data
        guard item.isFolder else { return }
        var used = Set<String>()
        self.children = (children[item.id] ?? []).map { child in
            var export = ProjectLibraryExport(child, children: children)
            // Different library names can have the same safe file name.
            let ext = export.data == nil ? "" : (export.fileName as NSString).pathExtension
            let stem = ext.isEmpty ? export.fileName : (export.fileName as NSString).deletingPathExtension
            var candidate = export.fileName, number = 2
            while !used.insert(candidate.precomposedStringWithCanonicalMapping.lowercased()).inserted {
                candidate = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
                number += 1
            }
            export.fileName = candidate
            return export
        }
    }

    /// Writes the item at `url`, never replacing anything there. A document
    /// is checked again, is never executable and is marked as received
    /// from elsewhere.
    func write(to url: URL) throws {
        let manager = FileManager.default
        guard let data else {
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
            for child in children {
                try child.write(to: url.appendingPathComponent(child.fileName, isDirectory: child.data == nil))
            }
            return
        }
        try ProjectLibraryPolicy.validateDocument(name: fileName, data: data)
        try data.write(to: url, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try ProjectLibraryOpening.markReceived(url)
    }
}

/// A library item dragged from the pane. Within the pane the drag moves the
/// item; Finder or another app receives a copy written where it is dropped,
/// and the library keeps the item.
final class ProjectLibraryFilePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let itemID: UUID
    /// The library when the drag began. Its files are made only if the item
    /// is dropped outside the pane, so dragging many rows stays quick.
    private let library: ProjectLibrary
    private let fileName: String
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init?(itemID: UUID, in library: ProjectLibrary) {
        guard let item = library.item(itemID) else { return nil }
        self.itemID = itemID
        self.library = library
        fileName = ProjectLibraryPolicy.fileName(item.name, isFolder: item.isFolder)
        super.init()
        fileType = item.isFolder ? UTType.folder.identifier
            : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data).identifier
        delegate = self
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [ProjectLibraryOutline.itemType] + super.writableTypes(for: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == ProjectLibraryOutline.itemType ? itemID.uuidString : super.pasteboardPropertyList(forType: type)
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { fileName }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let export = ProjectLibraryExport(itemID, in: library) else { throw LADError.message("That library item no longer exists.") }
            try export.write(to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}
