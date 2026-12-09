import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Who put an item in a design's library: the user, an agent, or LAD,
/// which starts a new design's library with its default folders.
enum ProjectLibraryContributor: String, Codable, Sendable {
    case user, agent, lad
}

/// A folder or document in a design's library. Items name their folder by
/// ID, so moving or renaming a folder changes only that folder's item.
struct ProjectLibraryItem: Codable, Sendable, Identifiable {
    var id = UUID()
    /// The containing folder; nil at the top level.
    var parentID: UUID?
    var name: String
    /// When the item last changed, as Finder dates files: a document's
    /// contents, or what a folder directly holds.
    var modifiedAt = Date()
    /// Who first added the item.
    var addedBy: ProjectLibraryContributor
    /// A document's exact bytes; nil for a folder.
    var data: Data?
    /// The SHA-256 of a document's bytes, its asset identity.
    var sha256: String?

    var isFolder: Bool { data == nil }
    var byteCount: Int { data?.count ?? 0 }
}

extension ProjectLibraryItem: Equatable {
    /// Documents compare by content hash, so autosave comparisons never
    /// compare document bytes. Only ProjectLibrary creates documents, with
    /// the hash of their bytes; archiving checks it again.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.parentID == rhs.parentID && lhs.name == rhs.name && lhs.modifiedAt == rhs.modifiedAt &&
            lhs.addedBy == rhs.addedBy && lhs.sha256 == rhs.sha256 && (lhs.data == nil) == (rhs.data == nil)
    }
}

/// A design's library: long-term documents kept with the design, such as
/// datasheets, process specifications, notes and the agent's memories,
/// arranged in folders. Every document passes `ProjectLibraryPolicy`, which
/// keeps programs and scripts out.
struct ProjectLibrary: Sendable, Equatable {
    static let maximumItems = 10_000
    /// Folders nest at most this deep, so a document is inside at most this
    /// many folders.
    static let maximumDepth = 32
    static let maximumDocumentBytes = 256_000_000
    static let maximumTotalBytes = 512_000_000

    private(set) var items: [ProjectLibraryItem] = []

    /// The folders a new design's library starts with, so each kind of
    /// document has the same place in every design: what the design must
    /// meet, the context it responds to, drawings and datasheets of
    /// off-the-shelf hardware and of other purchased parts, materials,
    /// process details, and the agent's memories.
    static let defaultFolders = ["Requirements", "References", "Hardware", "Components", "Materials", "Manufacturing", "Memory"]

    init() {}

    /// A new design's library: its default folders.
    static func initial(at date: Date = Date()) -> ProjectLibrary {
        var library = ProjectLibrary()
        for name in defaultFolders { _ = try? library.addFolder(named: name, in: nil, by: .lad, at: date) }
        return library
    }

    /// The items of a design that reading or saving already validated.
    init(validated items: [ProjectLibraryItem]) { self.items = items }

    /// A library of saved or proposed items, which must form a valid tree of
    /// uniquely named folders and permitted documents.
    init(validating items: [ProjectLibraryItem]) throws {
        guard items.count <= Self.maximumItems else { throw Self.failure("The library holds at most \(Self.maximumItems.formatted()) items.") }
        var byID = [UUID: ProjectLibraryItem](), names = Set<String>(), total = 0
        for item in items {
            guard byID.updateValue(item, forKey: item.id) == nil else { throw Self.failure("The library contains duplicate items.") }
            guard item.modifiedAt.timeIntervalSinceReferenceDate.isFinite else { throw Self.failure("A library item has an invalid date.") }
            guard names.insert(Self.nameKey(item.name, in: item.parentID)).inserted else {
                throw Self.failure("A library folder contains two items named “\(item.name)”.")
            }
            if let data = item.data {
                try ProjectLibraryPolicy.validateDocument(name: item.name, data: data)
                guard let hash = item.sha256, Self.validHash(hash) else { throw Self.failure("A library document has an invalid identity.") }
                guard data.count <= Self.maximumTotalBytes - total else { throw Self.totalFailure }
                total += data.count
            } else {
                guard item.sha256 == nil else { throw Self.failure("A library folder has a document identity.") }
                try ProjectLibraryPolicy.validateName(item.name)
            }
        }
        for item in items {
            var parent = item.parentID, depth = item.isFolder ? 1 : 0
            while let id = parent {
                guard let folder = byID[id], folder.isFolder else { throw Self.failure("A library item's folder is missing.") }
                depth += 1
                guard depth <= Self.maximumDepth, id != item.id else { throw Self.failure("The library's folders are nested too deeply.") }
                parent = folder.parentID
            }
        }
        self.items = items
    }

    var isEmpty: Bool { items.isEmpty }
    var documentCount: Int { items.lazy.filter { !$0.isFolder }.count }
    var folderCount: Int { items.count - documentCount }
    var totalBytes: Int { items.reduce(0) { $0 + $1.byteCount } }

    func item(_ id: UUID) -> ProjectLibraryItem? { items.first { $0.id == id } }

    /// Each folder's items, nil for the top level, in name order.
    func childrenByFolder() -> [UUID?: [ProjectLibraryItem]] {
        Dictionary(grouping: items, by: \.parentID).mapValues { $0.sorted(by: Self.nameOrder) }
    }

    func children(of folderID: UUID?) -> [ProjectLibraryItem] {
        items.filter { $0.parentID == folderID }.sorted(by: Self.nameOrder)
    }

    static func nameOrder(_ lhs: ProjectLibraryItem, _ rhs: ProjectLibraryItem) -> Bool {
        lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    /// The item's folder names and name, joined by "/".
    func path(of id: UUID) -> String? {
        var components = [String](), next: UUID? = id
        while let current = next, let item = item(current) {
            components.append(item.name)
            next = item.parentID
            guard components.count <= Self.maximumDepth + 1 else { return nil }
        }
        return components.isEmpty ? nil : components.reversed().joined(separator: "/")
    }

    /// The item at a "/"-separated path. Names match without regard to case,
    /// as they must be unique that way within a folder.
    func item(atPath path: String) throws -> ProjectLibraryItem? {
        let components = try Self.pathComponents(path)
        var parent: UUID?, found: ProjectLibraryItem?
        for (offset, name) in components.enumerated() {
            guard let item = child(named: name, in: parent) else { return nil }
            if offset < components.count - 1 {
                guard item.isFolder else { return nil }
                parent = item.id
            }
            found = item
        }
        return found
    }

    func child(named name: String, in folderID: UUID?) -> ProjectLibraryItem? {
        let key = Self.nameKey(name, in: folderID)
        return items.first { $0.parentID == folderID && Self.nameKey($0.name, in: $0.parentID) == key }
    }

    /// The item and everything inside it.
    func subtree(of id: UUID) -> Set<UUID> {
        var result: Set = [id], frontier = [id]
        let children = Dictionary(grouping: items, by: \.parentID)
        while let next = frontier.popLast() {
            for child in children[next] ?? [] where result.insert(child.id).inserted { frontier.append(child.id) }
        }
        return result
    }

    // MARK: - Editing

    @discardableResult
    mutating func addFolder(named name: String, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                            at date: Date = Date()) throws -> UUID {
        try ProjectLibraryPolicy.validateName(name)
        try requireFolder(folderID)
        guard depth(of: folderID) < Self.maximumDepth else { throw Self.failure("The library's folders are nested too deeply.") }
        try requireAvailable(name, in: folderID)
        guard items.count < Self.maximumItems else { throw Self.failure("The library holds at most \(Self.maximumItems.formatted()) items.") }
        let folder = ProjectLibraryItem(parentID: folderID, name: name, modifiedAt: date, addedBy: contributor)
        items.append(folder)
        touch(folderID, at: date)
        return folder.id
    }

    /// Adds a document, or with `replacing` replaces the contents of the
    /// document of that name in the folder, keeping its identity and who
    /// added it.
    @discardableResult
    mutating func addDocument(named name: String, data: Data, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                              at date: Date = Date(), replacing: Bool = false) throws -> UUID {
        try ProjectLibraryPolicy.validateDocument(name: name, data: data)
        try requireFolder(folderID)
        var replaced: Int?
        if let existing = child(named: name, in: folderID) {
            guard replacing, !existing.isFolder else {
                throw Self.failure("The library already contains an item named “\(existing.name)” there.")
            }
            replaced = items.firstIndex { $0.id == existing.id }
        }
        guard data.count <= Self.maximumTotalBytes - (totalBytes - (replaced.map { items[$0].byteCount } ?? 0)) else { throw Self.totalFailure }
        guard replaced != nil || items.count < Self.maximumItems else {
            throw Self.failure("The library holds at most \(Self.maximumItems.formatted()) items.")
        }
        let hash = SHA256.hexDigest(data)
        if let replaced {
            items[replaced].name = name
            items[replaced].data = data
            items[replaced].sha256 = hash
            items[replaced].modifiedAt = date
            return items[replaced].id
        }
        let document = ProjectLibraryItem(parentID: folderID, name: name, modifiedAt: date, addedBy: contributor, data: data, sha256: hash)
        items.append(document)
        touch(folderID, at: date)
        return document.id
    }

    mutating func rename(_ id: UUID, to name: String, at date: Date = Date()) throws {
        guard let item = item(id) else { throw Self.missing }
        try move(id, to: item.parentID, named: name, at: date)
    }

    /// Moves items into a folder, or to the top level for nil. Nothing moves
    /// unless every item can.
    mutating func move(_ ids: [UUID], to folderID: UUID?, at date: Date = Date()) throws {
        var moved = self
        // An item inside another moved folder moves with that folder.
        let subtrees = Dictionary(ids.map { ($0, subtree(of: $0)) }, uniquingKeysWith: { first, _ in first })
        for id in ids where !subtrees.contains(where: { $0.key != id && $0.value.contains(id) }) {
            guard let item = moved.item(id) else { throw Self.missing }
            try moved.move(id, to: folderID, named: item.name, at: date)
        }
        self = moved
    }

    /// Moves an item into a folder, or to the top level for nil, under a
    /// name. A folder moves with everything inside it. As in Finder, the
    /// item's own date stays, and the folders it leaves and enters change.
    mutating func move(_ id: UUID, to folderID: UUID?, named name: String, at date: Date = Date()) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw Self.missing }
        let item = items[index]
        if let data = item.data { try ProjectLibraryPolicy.validateDocument(name: name, data: data) }
        else { try ProjectLibraryPolicy.validateName(name) }
        try requireFolder(folderID)
        if let existing = child(named: name, in: folderID), existing.id != id {
            throw Self.failure("The library already contains an item named “\(existing.name)” there.")
        }
        if item.parentID != folderID {
            if let folderID, subtree(of: id).contains(folderID) { throw Self.failure("A folder can't be moved into itself.") }
            guard depth(of: folderID) + height(of: id) <= Self.maximumDepth else {
                throw Self.failure("The library's folders are nested too deeply.")
            }
        }
        guard item.parentID != folderID || item.name != name else { return }
        items[index].parentID = folderID
        items[index].name = name
        touch(item.parentID, at: date)
        touch(folderID, at: date)
    }

    /// Removes items with everything inside them; the folders they were in change.
    mutating func remove(_ ids: Set<UUID>, at date: Date = Date()) {
        var removed = Set<UUID>()
        for id in ids where !removed.contains(id) { removed.formUnion(subtree(of: id)) }
        let parents = Set(items.filter { removed.contains($0.id) }.compactMap(\.parentID)).subtracting(removed)
        items.removeAll { removed.contains($0.id) }
        for parent in parents { touch(parent, at: date) }
    }

    /// Dates a folder's change to what it directly holds.
    private mutating func touch(_ folderID: UUID?, at date: Date) {
        guard let folderID, let index = items.firstIndex(where: { $0.id == folderID }) else { return }
        items[index].modifiedAt = date
    }

    /// The folder that path components name inside `base`, creating missing
    /// folders for `contributor`. No components name `base` itself.
    mutating func folder(atPath components: [String], in base: UUID? = nil,
                         creatingFor contributor: ProjectLibraryContributor? = nil, at date: Date = Date()) throws -> UUID? {
        try requireFolder(base)
        var parent = base
        for name in components {
            if let existing = child(named: name, in: parent) {
                guard existing.isFolder else { throw Self.failure("“\(existing.name)” is a document, not a folder.") }
                parent = existing.id
            } else if let contributor {
                parent = try addFolder(named: name, in: parent, by: contributor, at: date)
            } else {
                throw Self.failure("The library has no folder “\(components.joined(separator: "/"))”.")
            }
        }
        return parent
    }

    /// A name not yet used in the folder: the name itself, or numbered before
    /// its extension as Finder keeps both items.
    func availableName(_ name: String, in folderID: UUID?) -> String {
        guard child(named: name, in: folderID) != nil else { return name }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for number in 2... {
            let candidate = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            if child(named: candidate, in: folderID) == nil { return candidate }
        }
        return name
    }

    static func pathComponents(_ path: String) throws -> [String] {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, components.count <= maximumDepth + 1 else { throw failure("Use a library path such as “Datasheets/Motor.pdf”.") }
        for component in components { try ProjectLibraryPolicy.validateName(component) }
        return components
    }

    // MARK: - Checks

    private func requireFolder(_ id: UUID?) throws {
        guard let id else { return }
        guard let folder = item(id) else { throw Self.missing }
        guard folder.isFolder else { throw Self.failure("“\(folder.name)” is a document, not a folder.") }
    }

    private func requireAvailable(_ name: String, in folderID: UUID?) throws {
        if let existing = child(named: name, in: folderID) {
            throw Self.failure("The library already contains an item named “\(existing.name)” there.")
        }
    }

    /// The number of folders down to and including `id`; 0 at the top level.
    private func depth(of id: UUID?) -> Int {
        var depth = 0, next = id
        while let current = next, let item = item(current) { depth += 1; next = item.parentID }
        return depth
    }

    /// The folder levels an item occupies: none for a document, and 1 for an
    /// empty folder.
    private func height(of id: UUID) -> Int {
        guard item(id)?.isFolder == true else { return 0 }
        return 1 + (items.filter { $0.parentID == id }.map { height(of: $0.id) }.max() ?? 0)
    }

    /// Names are unique in a folder regardless of case or Unicode composition,
    /// as in Finder.
    private static func nameKey(_ name: String, in folderID: UUID?) -> String {
        (folderID?.uuidString ?? "") + "/" + name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func validHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static let missing = failure("That library item no longer exists.")
    private static let totalFailure = failure("The library holds at most \(maximumTotalBytes / 1_000_000) MB of documents.")
    private static func failure(_ message: String) -> LADError { .message(message) }
}

/// What a library may hold. Only listed document formats are accepted:
/// a format the list leaves out can belong to an app that runs its contents
/// when opened, such as Terminal settings, Automator workflows or Shortcuts.
/// Formats that carry macros or scripts, such as HTML and macro-enabled or
/// legacy Office files, are left out too, and so are 3MF slicer projects,
/// whose settings can hold commands the slicer runs. An SVG must be a plain
/// drawing (`ProjectLibrarySVG`). Programs and scripts are refused by name,
/// by the system's type for the name, and by their contents.
enum ProjectLibraryPolicy {
    static let maximumNameBytes = 255

    static let documentExtensions: Set<String> = [
        "pdf", "txt", "md", "markdown", "rtf", "csv", "tsv", "json", "yaml", "yml", "toml",
        "docx", "xlsx", "pptx", "pages", "numbers", "key",
        "png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "heif", "webp", "bmp", "avif", "svg",
        "mov", "mp4", "m4v", "mp3", "m4a", "wav",
        "step", "stp", "stl", "obj", "iges", "igs", "dxf"
    ]

    /// Programs and scripts whose system types need not say so.
    private static let programExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "shortcut", "scpt", "scptd", "applescript",
        "pkg", "mpkg", "dmg", "jar", "class", "pyc", "pyo", "o", "a", "so", "dylib", "bundle", "framework", "plugin",
        "kext", "prefpane", "saver", "qlgenerator", "mdimporter", "osax", "xpc", "appex", "wasm", "exe", "dll", "msi",
        "bat", "cmd", "ps1", "vbs", "lnk", "desktop", "fileloc", "inetloc", "webloc", "url", "mobileconfig",
        "docm", "dotm", "xlsm", "xltm", "xlam", "pptm", "potm", "ppam", "sldm"
    ]

    private static let programTypes: [UTType] = [.executable, .script, .sourceCode, .application, .applicationBundle,
                                                 .bundle, .package, .unixExecutable]

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.utf8.count <= maximumNameBytes, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }) else {
            throw LADError.message("“\(name)” is not a valid library name. Use a name without “/” or “:” that doesn't start with a period.")
        }
    }

    /// Checks a document's name: its format must be a listed document format,
    /// and neither a program nor a script.
    static func validateDocumentName(_ name: String) throws {
        try validateName(name)
        let ext = (name as NSString).pathExtension.lowercased()
        if programExtensions.contains(ext) || isProgramType(ext) { throw programFailure(name) }
        guard documentExtensions.contains(ext) else {
            throw LADError.message("The library can't hold “\(name)”. It holds documents such as PDF, text and Markdown files, Office documents, images, audio, video and CAD exchange files.")
        }
    }

    /// Checks a document's name and contents. Run whenever a document is
    /// added, renamed or opened.
    static func validateDocument(name: String, data: Data) throws {
        try validateDocumentName(name)
        guard !data.isEmpty else { throw LADError.message("“\(name)” is empty.") }
        guard data.count <= ProjectLibrary.maximumDocumentBytes else {
            throw LADError.message("“\(name)” is larger than the library's \(ProjectLibrary.maximumDocumentBytes / 1_000_000) MB document limit.")
        }
        if let program = programContent(data) {
            throw LADError.message("“\(name)” contains \(program). The library can't hold programs or scripts.")
        }
        if (name as NSString).pathExtension.lowercased() == "svg", let content = ProjectLibrarySVG.activeContent(data) {
            throw LADError.message("“\(name)” has \(content). The library holds SVG drawings without scripts or web content.")
        }
    }

    /// The file name of an item's copy on disk, opened or dragged out: its
    /// library name with each character that could end a quoted string or
    /// start a command or option, in an app that puts the file's path into
    /// code, replaced by "_". A document keeps its extension.
    static func fileName(_ name: String, isFolder: Bool = false) -> String {
        let ext = isFolder ? "" : (name as NSString).pathExtension
        let stem = isFolder ? name : (name as NSString).deletingPathExtension
        let kept = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_.,()+"))
        var base = String(String.UnicodeScalarView(stem.unicodeScalars.map { kept.contains($0) ? $0 : "_" }))
        if base.isEmpty || base.hasPrefix("-") || base.hasPrefix(".") { base = "_" + base }
        return ext.isEmpty ? base : base + "." + ext
    }

    /// What kind of program the bytes start as, or nil for none LAD knows.
    static func programContent(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(8))
        func starts(_ magic: [UInt8]) -> Bool { bytes.starts(with: magic) }
        if [[0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE],
            [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF], [0xBE, 0xBA, 0xFE, 0xCA], [0xBF, 0xBA, 0xFE, 0xCA]].contains(where: starts) {
            return "a compiled program"
        }
        if starts([0x7F, 0x45, 0x4C, 0x46]) { return "a compiled program" }
        if starts([0x00, 0x61, 0x73, 0x6D]) { return "a WebAssembly program" }
        if starts(Array("!<arch>\n".utf8)) { return "a compiled library" }
        // A script, also behind a byte order mark or leading whitespace.
        var text = data.prefix(256)[...]
        if text.starts(with: [0xEF, 0xBB, 0xBF]) { text = text.dropFirst(3) }
        if text.drop(while: { [0x20, 0x09, 0x0A, 0x0D, 0x0C].contains($0) }).starts(with: Array("#!".utf8)) { return "a script" }
        // A Windows program: "MZ", then the offset of its "PE" signature.
        if starts([0x4D, 0x5A]), data.count >= 0x40 {
            let start = data.startIndex
            let offset = Int(data[start + 0x3C]) | Int(data[start + 0x3D]) << 8 | Int(data[start + 0x3E]) << 16 | Int(data[start + 0x3F]) << 24
            if offset >= 0x40, offset <= data.count - 4, data[(start + offset)..<(start + offset + 4)].elementsEqual([0x50, 0x45, 0, 0]) {
                return "a compiled program"
            }
        }
        return nil
    }

    private static func isProgramType(_ ext: String) -> Bool {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return programTypes.contains { type.conforms(to: $0) }
    }

    private static func programFailure(_ name: String) -> LADError {
        .message("“\(name)” is a program or script. The library can't hold programs or scripts.")
    }
}
