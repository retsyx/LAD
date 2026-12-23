import AppKit

/// A complete version of a design that iCloud set aside, because two Macs
/// changed the design at the same time. iCloud keeps it on every Mac until
/// one of them settles it.
struct ProjectConflictVersion: Sendable, Equatable, Identifiable {
    /// Stays the same for as long as iCloud keeps the version.
    struct ID: Hashable, @unchecked Sendable { let value: NSObject }

    var id: ID
    /// The version's own package. Reading it with coordination downloads it.
    var url: URL
    /// The Mac it was saved on.
    var computer: String?
    var date: Date?
}

/// Where a design's conflict versions are found and settled.
struct ProjectConflictVersions: Sendable {
    /// The versions of the design at a URL that nobody has settled.
    var unresolved: @Sendable (URL) -> [ProjectConflictVersion]
    /// Lets iCloud delete a version of the design at a URL, on every Mac.
    var resolve: @Sendable (ProjectConflictVersion, URL) throws -> Void

    static let iCloud = ProjectConflictVersions(
        unresolved: { url in
            (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).compactMap { version in
                guard let id = version.persistentIdentifier as? NSObject else { return nil }
                return ProjectConflictVersion(id: .init(value: id), url: version.url, computer: version.localizedNameOfSavingComputer,
                                              date: version.modificationDate)
            }
        },
        resolve: { version, url in
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { place in
                let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: place) ?? []
                guard let settled = versions.first(where: { version.id.value.isEqual($0.persistentIdentifier) }) else { return }
                settled.isResolved = true
                // The version no longer counts as a conflict. This frees its space.
                try? settled.remove()
            }
            if let coordinationError { throw coordinationError }
        })
}

/// Asks what to do with a version iCloud set aside.
@MainActor
enum ProjectConflictVersionPrompt {
    enum Choice { case keepBoth, discard, cancel }

    static func choose(_ version: ProjectConflictVersion, ofProjectNamed name: String, in window: NSWindow) async -> Choice {
        switch await alert(version, ofProjectNamed: name).beginSheetModal(for: window) {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    static func alert(_ version: ProjectConflictVersion, ofProjectNamed name: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "“\(name)” was also changed \(version.computer.map { "on \($0)" } ?? "elsewhere")."
        let date = version.date.map { " from \($0.formatted(date: .long, time: .shortened))" } ?? ""
        alert.informativeText = "iCloud kept a version of the design\(date) that this window doesn’t show. Keep Both saves it as a separate design beside this one. Discard deletes that version and its changes. Cancel leaves it in iCloud for later."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }
}
