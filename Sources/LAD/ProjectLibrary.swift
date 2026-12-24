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

/// A document's name and bytes that passed `ProjectLibraryPolicy`, with
/// their hash. They are checked and hashed when one is made, which can be
/// off the main actor, so adding it to a library doesn't repeat that work.
struct ProjectLibraryDocument: Sendable {
    let name: String
    let data: Data
    let sha256: String

    init(name: String, data: Data) throws {
        try ProjectLibraryPolicy.validateDocument(name: name, data: data)
        self.init(name: name, data: data, sha256: SHA256.hexDigest(data))
    }

    private init(name: String, data: Data, sha256: String) {
        self.name = name
        self.data = data
        self.sha256 = sha256
    }

    /// The same document under another name. Only another extension checks
    /// the bytes again, since what they may hold depends on it.
    func named(_ other: String) throws -> ProjectLibraryDocument {
        guard other != name else { return self }
        if Self.sameExtension(name, other) { try ProjectLibraryPolicy.validateDocumentName(other) }
        else { try ProjectLibraryPolicy.validateDocument(name: other, data: data) }
        return ProjectLibraryDocument(name: other, data: data, sha256: sha256)
    }

    static func sameExtension(_ lhs: String, _ rhs: String) -> Bool {
        (lhs as NSString).pathExtension.lowercased() == (rhs as NSString).pathExtension.lowercased()
    }
}

/// A design's library: long-term documents kept with the design, such as
/// datasheets, process specifications, notes and the agent's memories,
/// arranged in folders. Every document passes `ProjectLibraryPolicy`, which
/// keeps programs and scripts out. Lookups by identity, name and folder use
/// indexes that every edit keeps, so editing a large library stays fast.
struct ProjectLibrary: Sendable {
    static let maximumItems = 10_000
    /// Folders nest at most this deep, so a document is inside at most this
    /// many folders.
    static let maximumDepth = 32
    static let maximumDocumentBytes = 256_000_000
    static let maximumTotalBytes = 512_000_000

    /// The folders a new design's library starts with, so each kind of
    /// document has the same place in every design: what the design must
    /// meet, the context it responds to, drawings and datasheets of
    /// off-the-shelf hardware and of other purchased parts, materials,
    /// process details, and the agent's memories.
    static let defaultFolders = ["Requirements", "References", "Hardware", "Components", "Materials", "Manufacturing", "Memory"]

    private(set) var items: [ProjectLibraryItem] = []
    private(set) var totalBytes = 0
    private(set) var documentCount = 0
    /// The most the documents may total. The design's other files share its
    /// overall limit, so its owner can lower this for an edit.
    var capacity = maximumTotalBytes
    private var positions = [UUID: Int]()
    private var names = [String: UUID]()
    private var contents = [UUID?: Set<UUID>]()

    init() {}

    /// A new design's library: its default folders.
    static func initial(at date: Date = Date()) -> ProjectLibrary {
        var library = ProjectLibrary()
        for name in defaultFolders { _ = try? library.addFolder(named: name, in: nil, by: .lad, at: date) }
        return library
    }

    /// Whether nobody has put anything in it.
    var holdsOnlyDefaultFolders: Bool {
        items.allSatisfy { $0.isFolder && $0.parentID == nil && Self.defaultFolders.contains($0.name) }
    }

    /// The items of a design that reading or saving already validated.
    init(validated items: [ProjectLibraryItem]) {
        self.items = items
        reindex()
    }

    /// A library of saved items, which must form a valid tree of uniquely
    /// named folders and documents. A document's contents were checked when
    /// it was added, so only its name is checked again.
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
                guard let hash = item.sha256, Self.validHash(hash) else { throw Self.failure("A library document has an invalid identity.") }
                guard !data.isEmpty, data.count <= Self.maximumDocumentBytes else {
                    throw Self.failure("A library document is empty or larger than the document limit.")
                }
                try ProjectLibraryPolicy.validateDocumentName(item.name)
                guard data.count <= Self.maximumTotalBytes - total else { throw Self.failure(Self.totalMessage(Self.maximumTotalBytes)) }
                total += data.count
            } else {
                guard item.sha256 == nil else { throw Self.failure("A library folder has a document identity.") }
                try ProjectLibraryPolicy.validateFolderName(item.name)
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
        reindex()
    }

    var isEmpty: Bool { items.isEmpty }
    var folderCount: Int { items.count - documentCount }

    func item(_ id: UUID) -> ProjectLibraryItem? { positions[id].map { items[$0] } }

    /// The documents among `ids` that the library holds, in their order.
    func documents(_ ids: [UUID]) -> [ProjectLibraryItem] {
        ids.compactMap { id in item(id).flatMap { $0.isFolder ? nil : $0 } }
    }

    /// Each folder's items, nil for the top level, in name order.
    func childrenByFolder() -> [UUID?: [ProjectLibraryItem]] {
        Dictionary(grouping: items, by: \.parentID).mapValues { $0.sorted(by: Self.nameOrder) }
    }

    func children(of folderID: UUID?) -> [ProjectLibraryItem] {
        (contents[folderID] ?? []).compactMap(item).sorted(by: Self.nameOrder)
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
        names[Self.nameKey(name, in: folderID)].flatMap(item)
    }

    /// The item and everything inside it.
    func subtree(of id: UUID) -> Set<UUID> {
        var result: Set = [id], frontier = [id]
        while let next = frontier.popLast() {
            for child in contents[next] ?? [] where result.insert(child).inserted { frontier.append(child) }
        }
        return result
    }

    /// The documents inside a folder, at any depth.
    func documentCount(inside folderID: UUID) -> Int {
        subtree(of: folderID).reduce(0) { $0 + (item($1)?.isFolder == false ? 1 : 0) }
    }

    // MARK: - Editing

    @discardableResult
    mutating func addFolder(named name: String, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                            at date: Date = Date()) throws -> UUID {
        try ProjectLibraryPolicy.validateFolderName(name)
        try requireFolder(folderID)
        guard depth(of: folderID) < Self.maximumDepth else { throw Self.failure("The library's folders are nested too deeply.") }
        try requireAvailable(name, in: folderID)
        guard items.count < Self.maximumItems else { throw Self.failure("The library holds at most \(Self.maximumItems.formatted()) items.") }
        let folder = ProjectLibraryItem(parentID: folderID, name: name, modifiedAt: date, addedBy: contributor)
        append(folder)
        touch(folderID, at: date)
        return folder.id
    }

    /// Adds a document that `ProjectLibraryDocument` checked, or with
    /// `replacing` puts its contents in the document of that name in the
    /// folder, keeping that document's identity and who added it.
    @discardableResult
    mutating func addDocument(_ document: ProjectLibraryDocument, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                              at date: Date = Date(), replacing: Bool = false) throws -> UUID {
        try requireFolder(folderID)
        var replaced: Int?
        if let existing = child(named: document.name, in: folderID) {
            guard replacing, !existing.isFolder else {
                throw Self.failure("The library already contains an item named “\(existing.name)” there.")
            }
            replaced = positions[existing.id]
        }
        let freed = replaced.map { items[$0].byteCount } ?? 0
        guard document.data.count <= capacity - (totalBytes - freed) else { throw Self.failure(Self.totalMessage(capacity)) }
        guard replaced != nil || items.count < Self.maximumItems else {
            throw Self.failure("The library holds at most \(Self.maximumItems.formatted()) items.")
        }
        if let replaced {
            items[replaced].name = document.name
            items[replaced].data = document.data
            items[replaced].sha256 = document.sha256
            items[replaced].modifiedAt = date
            totalBytes += document.data.count - freed
            return items[replaced].id
        }
        let item = ProjectLibraryItem(parentID: folderID, name: document.name, modifiedAt: date, addedBy: contributor,
                                      data: document.data, sha256: document.sha256)
        append(item)
        touch(folderID, at: date)
        return item.id
    }

    @discardableResult
    mutating func addDocument(named name: String, data: Data, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                              at date: Date = Date(), replacing: Bool = false) throws -> UUID {
        try addDocument(ProjectLibraryDocument(name: name, data: data), in: folderID, by: contributor, at: date, replacing: replacing)
    }

    mutating func rename(_ id: UUID, to name: String, at date: Date = Date()) throws {
        guard let item = item(id) else { throw Self.missing }
        try move(id, to: item.parentID, named: name, at: date)
    }

    /// Moves items into a folder, or to the top level for nil. Nothing moves
    /// unless every item can.
    mutating func move(_ ids: [UUID], to folderID: UUID?, at date: Date = Date()) throws {
        let moving = Set(ids)
        // An item inside another moved folder moves with that folder.
        func insideAnother(_ id: UUID) -> Bool {
            var next = item(id)?.parentID
            while let current = next {
                if moving.contains(current) { return true }
                next = item(current)?.parentID
            }
            return false
        }
        var moved = self
        for id in ids where !insideAnother(id) {
            guard let item = moved.item(id) else { throw Self.missing }
            try moved.move(id, to: folderID, named: item.name, at: date)
        }
        self = moved
    }

    /// Moves an item into a folder, or to the top level for nil, under a
    /// name. A folder moves with everything inside it. As in Finder, the
    /// item's own date stays, and the folders it leaves and enters change.
    mutating func move(_ id: UUID, to folderID: UUID?, named name: String, at date: Date = Date()) throws {
        guard let index = positions[id] else { throw Self.missing }
        let item = items[index]
        if item.isFolder { try ProjectLibraryPolicy.validateFolderName(name) }
        else if name != item.name, let data = item.data {
            // The bytes were checked for their extension; only another one checks them again.
            if ProjectLibraryDocument.sameExtension(item.name, name) { try ProjectLibraryPolicy.validateDocumentName(name) }
            else { try ProjectLibraryPolicy.validateDocument(name: name, data: data) }
        }
        try requireFolder(folderID)
        if let existing = child(named: name, in: folderID), existing.id != id {
            throw Self.failure("The library already contains an item named “\(existing.name)” there.")
        }
        if item.parentID != folderID {
            if let folderID, isInside(folderID, id) { throw Self.failure("A folder can't be moved into itself.") }
            guard depth(of: folderID) + height(of: id) <= Self.maximumDepth else {
                throw Self.failure("The library's folders are nested too deeply.")
            }
        }
        guard item.parentID != folderID || item.name != name else { return }
        names.removeValue(forKey: Self.nameKey(item.name, in: item.parentID))
        contents[item.parentID]?.remove(id)
        items[index].parentID = folderID
        items[index].name = name
        names[Self.nameKey(name, in: folderID)] = id
        contents[folderID, default: []].insert(id)
        touch(item.parentID, at: date)
        touch(folderID, at: date)
    }

    /// Removes items with everything inside them; the folders they were in change.
    mutating func remove(_ ids: Set<UUID>, at date: Date = Date()) {
        var removed = Set<UUID>()
        for id in ids where !removed.contains(id) && positions[id] != nil { removed.formUnion(subtree(of: id)) }
        guard !removed.isEmpty else { return }
        let parents = Set(removed.compactMap { item($0)?.parentID }).subtracting(removed)
        items.removeAll { removed.contains($0.id) }
        reindex()
        for parent in parents { touch(parent, at: date) }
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

    // MARK: - Indexes

    private mutating func append(_ item: ProjectLibraryItem) {
        items.append(item)
        index(item, at: items.count - 1)
    }

    private mutating func index(_ item: ProjectLibraryItem, at position: Int) {
        positions[item.id] = position
        names[Self.nameKey(item.name, in: item.parentID)] = item.id
        contents[item.parentID, default: []].insert(item.id)
        totalBytes += item.byteCount
        if !item.isFolder { documentCount += 1 }
    }

    private mutating func reindex() {
        positions = [:]; names = [:]; contents = [:]; totalBytes = 0; documentCount = 0
        for (position, item) in items.enumerated() { index(item, at: position) }
    }

    /// Dates a folder's change to what it directly holds.
    private mutating func touch(_ folderID: UUID?, at date: Date) {
        guard let folderID, let index = positions[folderID] else { return }
        items[index].modifiedAt = date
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

    /// Whether `folderID` is the item `id` or inside it.
    private func isInside(_ folderID: UUID, _ id: UUID) -> Bool {
        var next: UUID? = folderID
        while let current = next {
            if current == id { return true }
            next = item(current)?.parentID
        }
        return false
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
        return 1 + ((contents[id] ?? []).map { height(of: $0) }.max() ?? 0)
    }

    /// Names are unique in a folder regardless of case or Unicode composition,
    /// as in Finder.
    private static func nameKey(_ name: String, in folderID: UUID?) -> String {
        (folderID?.uuidString ?? "") + "/" + name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func validHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func capacityFailure(_ capacity: Int) -> LADError { failure(totalMessage(capacity)) }

    private static func totalMessage(_ capacity: Int) -> String {
        capacity < maximumTotalBytes
            ? "The design has room for \(max(0, capacity) / 1_000_000) MB of library documents beside its other files, which share its 1,024 MB limit. Save New continues from the current version in a new design."
            : "The library holds at most \(maximumTotalBytes / 1_000_000) MB of documents."
    }

    private static let missing = failure("That library item no longer exists.")
    private static func failure(_ message: String) -> LADError { .message(message) }
}

extension ProjectLibrary: Equatable {
    /// The indexes and capacity follow from the items.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.items == rhs.items }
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

    /// Folders macOS would treat as a package once dragged out, besides
    /// apps and other program bundles.
    private static let packageExtensions: Set<String> = ["lad", "rtfd", "pages", "numbers", "key", "photoslibrary", "xcodeproj",
                                                         "xcworkspace", "playground", "swiftpm"]

    /// Checks a folder's name: besides being a valid name, it must not make
    /// macOS treat the folder, once dragged out, as an app or other package.
    static func validateFolderName(_ name: String) throws {
        try validateName(name)
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return }
        let directoryType = UTType(filenameExtension: ext, conformingTo: .directory)
        if programExtensions.contains(ext) || packageExtensions.contains(ext) || isProgramType(ext)
            || directoryType.map({ $0.conforms(to: .package) || $0.conforms(to: .bundle) }) == true {
            throw LADError.message("“\(name)” can't name a folder: macOS treats a folder with that extension as an app or package.")
        }
    }

    static func validateName(_ name: String) throws {
        guard !NameText.isBlank(name), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.utf8.count <= maximumNameBytes, name.unicodeScalars.first != ".",
              !NameText.contains(["/", ":"], in: name), !NameText.holdsRefusedCharacters(name) else {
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
