import Foundation

/// The design's demonstrations by the version each shows, as the
/// conversation lists them alone: versions in history order, and each
/// version's demonstrations in conversation order, then the order their
/// response staged them. Only versions with demonstrations are listed, and a
/// demonstration whose version no longer exists is left out.
struct ProjectDemonstrationCatalog: Equatable, Sendable {
    struct Entry: Equatable, Sendable, Identifiable {
        struct ID: Hashable, Sendable {
            var responseMessageID: UUID
            var index: Int
        }

        var responseMessageID: UUID
        /// Its place among the response's demonstrations.
        var index: Int
        var demonstration: ProjectDemonstration

        var id: ID { ID(responseMessageID: responseMessageID, index: index) }
    }

    struct Version: Equatable, Sendable, Identifiable {
        var revisionID: UUID
        /// The version's name, as the version menu shows it.
        var name: String
        var entries: [Entry]

        var id: UUID { revisionID }
    }

    var versions: [Version] = []

    init() {}

    init(messages: [ChatMessage], revisions: [ProjectRevision]) {
        var entries = [UUID: [Entry]]()
        for message in messages where message.role == "assistant" {
            for (index, demonstration) in (message.demonstrations ?? []).enumerated() {
                entries[demonstration.revisionID, default: []].append(
                    Entry(responseMessageID: message.id, index: index, demonstration: demonstration))
            }
        }
        guard !entries.isEmpty else { return }
        versions = revisions.enumerated().compactMap { position, revision in
            entries[revision.id].map {
                Version(revisionID: revision.id, name: ProjectRevisionNaming.displayName(revision.name, position: position), entries: $0)
            }
        }
    }

    var isEmpty: Bool { versions.isEmpty }

    /// Every listed demonstration, in the order listed.
    var entries: [Entry] { versions.flatMap(\.entries) }
}
