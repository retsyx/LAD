import Foundation

/// What the library pane's outline lists: the whole library, or during a
/// search what the search finds. A search finds the items whose names
/// contain its text, ignoring case and diacritics as the conversation's
/// search does. It lists each found item, the folders around it, and
/// everything inside a found folder.
struct ProjectLibraryOutlineContents {
    /// Each folder's listed items, nil for the top level, in name order.
    private(set) var children = [UUID?: [ProjectLibraryItem]]()
    /// The found items; empty without a search.
    private(set) var foundIDs = Set<UUID>()
    /// The folders a search opens, so that every found item shows.
    private(set) var openedFolderIDs = Set<UUID>()
    private(set) var listedIDs = Set<UUID>()
    let isSearch: Bool

    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    init(library: ProjectLibrary = ProjectLibrary(), query: String = "") {
        self.init(children: library.childrenByFolder(), query: query)
    }

    /// The contents of a library whose items `all` holds by folder, nil for
    /// the top level, in name order (see `ProjectLibrary.childrenByFolder`).
    init(children all: [UUID?: [ProjectLibraryItem]], query: String) {
        guard let text = Self.searchText(query) else {
            children = all
            listedIDs = Set(all.values.lazy.joined().map(\.id))
            isSearch = false
            return
        }
        isSearch = true
        /// Lists what the search shows of a folder's items, all of them
        /// inside a found folder, and returns whether it found any.
        func list(_ folderID: UUID?, insideFound: Bool) -> Bool {
            var found = false, listed = [ProjectLibraryItem]()
            for item in all[folderID] ?? [] {
                let isFound = Self.finds(text, in: item.name)
                let holdsFound = item.isFolder && list(item.id, insideFound: insideFound || isFound)
                if isFound { foundIDs.insert(item.id) }
                if holdsFound { openedFolderIDs.insert(item.id) }
                if isFound || holdsFound { found = true }
                if insideFound || isFound || holdsFound { listed.append(item); listedIDs.insert(item.id) }
            }
            if !listed.isEmpty { children[folderID] = listed }
            return found
        }
        _ = list(nil, insideFound: false)
    }

    func lists(_ id: UUID) -> Bool { listedIDs.contains(id) }

    /// The text a query searches for, or nil when it searches for nothing:
    /// whitespace around it is not part of it.
    static func searchText(_ query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Whether a query finds any of the library's items.
    static func finds(_ query: String, in library: ProjectLibrary) -> Bool {
        guard let text = searchText(query) else { return false }
        return library.items.contains { finds(text, in: $0.name) }
    }

    private static func finds(_ text: String, in name: String) -> Bool {
        name.range(of: text, options: options) != nil
    }
}
