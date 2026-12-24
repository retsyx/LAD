import CryptoKit
import Foundation

/// Portable project serialization. All methods are nonisolated so callers can
/// read, validate and encode large geometry snapshots on a background task.
enum ProjectStore {
    // Leave room for a maximum-size input encoded in the archive asset table.
    static let maximumFileBytes = 1_024_000_000
    static let maximumSTEPBytes = 512_000_000
    static let maximumActivityTextBytes = 256_000_000
    static let maximumRevisions = 1_000
    static let maximumMessages = 10_000
    static let maximumDraftBytes = 1_000_000
    static let maximumTasks = 10_000
    static let maximumEvents = 100_000
    private static let maximumActivityTitleBytes = 16_384
    private static let maximumActivityFiles = 64
    private static let coordinateLimit = 1_000_000.0

    /// Disk documents are directory packages only. The former single-file
    /// archive codec lives with the tests and the development converter.
    static func read(from url: URL, caching: Bool = true) throws -> LADProject {
        try ProjectPackage.read(from: url, caching: caching)
    }

    /// The design identity from the package manifest alone.
    static func projectID(at url: URL) throws -> UUID? {
        try ProjectPackage.projectID(at: url)
    }

    static func rename(_ source: URL, to destination: URL) throws {
        try ProjectPackage.rename(source, to: destination)
    }

    /// Releases the parsed package history kept for a design's next autosave.
    static func releaseCache(for url: URL) {
        ProjectPackage.discardSession(at: url)
    }

    /// The root is the authoritative conflict baseline, independent of caches
    /// and of dependency files staged by an interrupted save.
    static func readArchive(from url: URL) throws -> Data {
        try ProjectPackage.rootData(from: url)
    }

    @discardableResult
    static func write(_ project: LADProject, to url: URL, thumbnail: Data? = nil, beforePublication: (() throws -> Void)? = nil) throws -> Data {
        try ProjectPackage.write(project, to: url, thumbnail: thumbnail, beforePublication: beforePublication)
    }

    /// Checks a design's structure: counts, identities, names, sizes and
    /// links. Contents were checked when they were imported or built, so
    /// saved attachments, library documents, inputs, previews and activity
    /// snapshots are trusted beyond their records.
    ///
    /// A previous value may be supplied only from a fully validated package
    /// session whose authoritative manifest bytes are still unchanged. Reuse
    /// record-local checks, while rechecking counts, identities and links.
    static func validate(_ project: LADProject, validatedPrevious: LADProject? = nil) throws {
        guard project.formatVersion == 1 else { throw invalid("Unsupported format version \(project.formatVersion).") }
        guard project.partsPaneFraction.isFinite, (0...1).contains(project.partsPaneFraction) else {
            throw invalid("The saved sidebar layout is invalid.")
        }
        if let name = project.projectName {
            do { try ProjectNaming.validateSavedName(name) }
            catch { throw invalid("The saved design name is invalid. \(error.localizedDescription)") }
        }
        if let settings = project.codexSettings { try validateCodexSettings(settings) }
        if let draft = project.draftPrompt, draft.utf8.count > maximumDraftBytes {
            throw invalid("The saved draft exceeds the request size limit.")
        }
        if let attachments = project.draftAttachments,
           validatedPrevious == nil || attachments != validatedPrevious?.draftAttachments {
            try validateAttachments(attachments)
        }
        if let queue = project.queuedRequests {
            guard queue.count <= 10_000, Set(queue.map(\.id)).count == queue.count else {
                throw invalid("The request queue contains too many items or duplicate IDs.")
            }
            let oldRequests = Dictionary(uniqueKeysWithValues: (validatedPrevious?.queuedRequests ?? []).map { ($0.id, $0) })
            for request in queue where oldRequests[request.id] != request {
                guard request.content.utf8.count <= 1_000_000,
                      !request.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request.attachments?.isEmpty == false,
                      request.date.timeIntervalSinceReferenceDate.isFinite else {
                    throw invalid("A queued request is empty, oversized, or invalid.")
                }
                if let attachments = request.attachments { try validateAttachments(attachments) }
                if let settings = request.codexSettings { try validateCodexSettings(settings) }
                if let view = request.requestView {
                    try view.validate()
                    guard request.originRevisionID.map({ $0 == view.revisionID }) ?? true else {
                        throw invalid("A queued request's view belongs to another version.")
                    }
                }
            }
        }
        if let colors = project.recentPartColors {
            guard colors.count <= PartColor.maximumRecentCount,
                  colors.allSatisfy(\.isValid), Set(colors).count == colors.count else {
                throw invalid("The saved recent part colors are invalid.")
            }
        }
        if let materials = project.projectMaterials {
            do { try PartMaterialState.validateDesignMaterials(materials) }
            catch { throw invalid("The saved design materials are invalid.") }
        }
        if let library = project.library, validatedPrevious == nil || library != validatedPrevious?.library {
            do { _ = try ProjectLibrary(validating: library) }
            catch { throw invalid("The design's library is invalid. \(error.localizedDescription)") }
        }
        if let expanded = project.libraryExpandedFolderIDs {
            let folders = Set((project.library ?? []).lazy.filter(\.isFolder).map(\.id))
            guard expanded.count <= folders.count, Set(expanded).count == expanded.count, expanded.allSatisfy(folders.contains) else {
                throw invalid("The library's open folders are invalid.")
            }
        }
        guard project.revisions.count <= maximumRevisions, project.messages.count <= maximumMessages else {
            throw invalid("Design contains too many revisions or messages.")
        }
        guard Set(project.revisions.map(\.id)).count == project.revisions.count,
              Set(project.messages.map(\.id)).count == project.messages.count else {
            throw invalid("Revision and message IDs must be unique.")
        }
        if let selected = project.selectedRevisionID, !project.revisions.contains(where: { $0.id == selected }) {
            throw invalid("The selected revision does not exist.")
        }
        let oldMessages = Dictionary(uniqueKeysWithValues: (validatedPrevious?.messages ?? []).map { ($0.id, $0) })
        for message in project.messages where oldMessages[message.id] != message {
            guard ["user", "assistant", "system"].contains(message.role),
                  message.content.utf8.count <= 1_000_000, message.date.timeIntervalSinceReferenceDate.isFinite else {
                throw invalid("Chat history contains an invalid message.")
            }
            if let attachments = message.attachments { try validateAttachments(attachments) }
            if let view = message.requestView {
                guard message.role == "user" else { throw invalid("Only user requests may contain a request view.") }
                try view.validate()
                guard message.originRevisionID.map({ $0 == view.revisionID }) ?? true else {
                    throw invalid("A request's view belongs to another version.")
                }
            }
            if let documents = message.libraryDocumentIDs {
                guard message.role == "assistant", ["response", "final_answer"].contains(message.phase),
                      (1...ProjectLibrary.maximumItems).contains(documents.count), Set(documents).count == documents.count else {
                    throw invalid("Chat history contains invalid library document references.")
                }
            }
            if message.originRevisionID != nil, message.role != "user" {
                throw invalid("Only user requests may reference the version they were made on.")
            }
            if let phase = message.phase {
                guard message.role == "assistant", ["commentary", "response", "final_answer"].contains(phase) else {
                    throw invalid("Chat history contains an invalid assistant message phase.")
                }
            }
        }
        if let taskAudits = project.taskAudits {
            try validateTaskAudits(taskAudits, messages: project.messages, validatedPrevious: validatedPrevious?.taskAudits,
                                   revisionIDs: Set(project.revisions.map(\.id)))
        }
        let messageIndices = Dictionary(uniqueKeysWithValues: project.messages.enumerated().map { ($0.element.id, $0.offset) })
        let oldRevisions = Dictionary(uniqueKeysWithValues: (validatedPrevious?.revisions ?? []).map { ($0.id, $0) })
        for revision in project.revisions {
            if revision.userMessageID != nil || revision.responseMessageID != nil {
                guard let userID = revision.userMessageID, let responseID = revision.responseMessageID,
                      let userIndex = messageIndices[userID], let responseIndex = messageIndices[responseID],
                      userIndex < responseIndex, project.messages[userIndex].role == "user",
                      project.messages[responseIndex].role == "assistant",
                      project.messages[responseIndex].phase != "commentary",
                      project.messages[responseIndex].phase != "response" else {
                    throw invalid("A saved design contains invalid conversation references.")
                }
            }
            if let previous = oldRevisions[revision.id], ProjectPackage.sameRevision(revision, previous),
               revision.preview == nil { continue }
            try validateRevision(revision)
        }
    }

    private static func validateRevision(_ revision: ProjectRevision) throws {
        guard revision.date.timeIntervalSinceReferenceDate.isFinite else { throw invalid("A revision date is invalid.") }
        if let name = revision.name {
            do { try ProjectRevisionNaming.validateSavedName(name) }
            catch { throw invalid("A saved version name is invalid. \(error.localizedDescription)") }
        }
        if let runtime = revision.runtime {
            guard [runtime.python, runtime.cadquery, runtime.ocp].allSatisfy({
                !$0.isEmpty && $0.utf8.count <= 256 &&
                $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            }) else { throw invalid("The saved CAD runtime metadata is invalid.") }
        }
        try validateModel(revision.model)
        if let positions = revision.jointPositions {
            guard positions.count <= 8_192, positions.allSatisfy({
                validPartID($0.key) && $0.value.isFinite && abs($0.value) <= 1e9
            }) else { throw invalid("The saved assembly positions are invalid.") }
        }
        if let preview = revision.preview { try validatePreviewStructure(preview) }
        let parts = revision.parts ?? revision.preview?.parts
        let indices = parts?.flatMap(\.allSolidIndices) ?? []
        guard indices.allSatisfy({ (0..<4_096).contains($0) }) else { throw invalid("The saved parts contain invalid solid indices.") }
        let solidCount = revision.preview?.solids ?? indices.max().map { $0 + 1 } ?? 0
        if let parts { try validatePartHierarchy(parts, solidCount: solidCount) }
        if let layout = revision.partLayout {
            try validatePartHierarchy(layout.nodes, solidCount: solidCount)
            let folderIDs = Set(layout.nodes.flatMap(\.flattened).filter(\.isGroup).map(\.id))
            guard layout.movedNodeIDs.count <= 8_192, layout.userFolderIDs.count <= 8_192, layout.renamedNodes.count <= 8_192,
                  layout.collapsedNodeIDs.count <= 8_192,
                  Set(layout.collapsedNodeIDs).count == layout.collapsedNodeIDs.count,
                  layout.collapsedNodeIDs.allSatisfy({ folderIDs.contains($0) }),
                  layout.movedNodeIDs.allSatisfy(validPartID), layout.userFolderIDs.allSatisfy(validPartID),
                  layout.renamedNodes.allSatisfy({ validPartID($0.key) && validPartName($0.value) }) else {
                throw invalid("The saved parts layout contains invalid edit metadata.")
            }
        }
        if let hidden = revision.hiddenSolids {
            guard hidden.count <= solidCount, Set(hidden).count == hidden.count,
                  hidden.allSatisfy({ $0 >= 0 && $0 < solidCount }) else {
                throw invalid("The saved part visibility is invalid.")
            }
        }
        if let colors = revision.partColors {
            let colorNodes = revision.partLayout?.nodes ?? parts ?? (0..<solidCount).map {
                PartNode(id: "solid/\($0)", name: "Part \($0 + 1)", solidIndices: [$0])
            }
            // An assembly node may own geometry in addition to children.
            // Colors address each node's own solids, never an empty folder.
            let physicalIDs = Set(colorNodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map(\.id))
            guard colors.count <= 4_096, colors.allSatisfy({ physicalIDs.contains($0.key) && $0.value.isValid }) else {
                throw invalid("The saved part colors are invalid or refer to missing parts.")
            }
        }
        if let materials = revision.partMaterials {
            let nodes = revision.partLayout?.nodes ?? parts ?? (0..<solidCount).map {
                PartNode(id: "solid/\($0)", name: "Part \($0 + 1)", solidIndices: [$0])
            }
            let physicalIDs = PartMaterialState.physicalIDs(in: nodes)
            guard materials.count <= PartMaterialState.maximumAssignments,
                  materials.allSatisfy({ physicalIDs.contains($0.key) && $0.value.isValid }) else {
                throw invalid("The saved part materials are invalid or refer to missing parts.")
            }
        }
    }

    private static func validateCodexSettings(_ settings: CodexProjectSettings) throws {
        func validModel(_ value: String) -> Bool {
            value.utf8.count <= 256 && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
        func validChoice(_ model: String, _ effort: String, _ memory: [String: String]) -> Bool {
            validModel(model) && CodexReasoningEffort(rawValue: effort) != nil && memory.count <= 256 &&
                memory.allSatisfy({ validModel($0.key) && CodexReasoningEffort(rawValue: $0.value) != nil })
        }
        guard validChoice(settings.model, settings.reasoningEffort, settings.reasoningByModel),
              settings.otherAgents.count < AgentVendor.allCases.count,
              settings.otherAgents.allSatisfy({ key, choice in
                  AgentVendor(rawValue: key).map { $0 != settings.vendor } == true &&
                      validChoice(choice.model, choice.reasoningEffort, choice.reasoningByModel)
              }) else {
            throw invalid("The saved model or reasoning selection is invalid.")
        }
    }

    private static func validateAttachments(_ attachments: [SourceAttachment]) throws {
        do { try SourceImport.validateAttachments(attachments) }
        catch { throw invalid(error.localizedDescription) }
    }

    /// Checks a preview the engine built: its structure, and that its
    /// vertices, edges and normals fit its bounds and are finite.
    static func validatePreview(_ mesh: PreviewMesh) throws {
        try validatePreviewStructure(mesh)
        let span = (0..<3).map { mesh.bounds[$0 + 3] - mesh.bounds[$0] }.max() ?? 0
        let tolerance = max(0.0001, span * 0.000001)
        // The engine rounds coordinates to Float, by more than this tolerance
        // far from the origin. Rounding keeps their order, so limits rounded
        // alike contain every rounded point of the design and nothing more.
        let lower = (0..<3).map { Float(mesh.bounds[$0] - tolerance) }
        let upper = (0..<3).map { Float(mesh.bounds[$0 + 3] + tolerance) }
        // Coordinates are packed xyz; the axis is the position within each triple.
        func inBounds(_ points: [Float]) -> Bool {
            for (index, value) in points.enumerated() {
                let axis = index % 3
                guard validCoordinate(Double(value)), value >= lower[axis], value <= upper[axis] else { return false }
            }
            return true
        }
        guard inBounds(mesh.positions), inBounds(mesh.edgePoints) else {
            throw invalid("Embedded preview contains invalid vertices, triangles or edges.")
        }
        if mesh.vertexNormals != nil, !mesh.hasValidNormals {
            throw invalid("Preview surface normals are invalid.")
        }
    }

    /// Checks the counts, indices and mappings that drawing and selecting a
    /// preview rely on. A saved preview's geometry was checked when it was built.
    private static func validatePreviewStructure(_ mesh: PreviewMesh) throws {
        guard mesh.positions.count.isMultiple(of: 3), mesh.triangleIndices.count.isMultiple(of: 3),
              mesh.edgePoints.count.isMultiple(of: 6),
              (1...1_000_000).contains(mesh.vertexCount),
              (1...1_000_000).contains(mesh.triangleCount), mesh.edgeSegmentCount <= 250_000,
              mesh.bounds.count == 6, mesh.bounds.allSatisfy(validCoordinate),
              (0..<3).allSatisfy({ mesh.bounds[$0] <= mesh.bounds[$0 + 3] }),
              (0..<3).contains(where: { mesh.bounds[$0] < mesh.bounds[$0 + 3] }),
              mesh.volume > 0, mesh.volume <= CADMeasurements.sizeLimit, mesh.area > 0, mesh.area <= CADMeasurements.sizeLimit,
              (1...4_096).contains(mesh.solids), mesh.faces > 0,
              mesh.buildSeconds.isFinite, mesh.buildSeconds >= 0, (1...256).contains(mesh.threads),
              mesh.stepPath.utf8.count <= 16_384 else { throw invalid("Embedded preview metadata is invalid.") }
        let vertexCount = UInt32(mesh.vertexCount)
        guard mesh.triangleIndices.allSatisfy({ $0 < vertexCount }) else {
            throw invalid("Embedded preview contains invalid vertices, triangles or edges.")
        }
        if let normals = mesh.vertexNormals, normals.count != mesh.positions.count {
            throw invalid("Preview surface normals are invalid.")
        }
        if let mapping = mesh.triangleSolids {
            guard mapping.count == mesh.triangleCount,
                  mapping.allSatisfy({ $0 >= 0 && $0 < mesh.solids }),
                  Set(mapping) == Set(0..<mesh.solids) else {
                throw invalid("Embedded preview solid selection data is invalid.")
            }
        }
        if let mapping = mesh.edgeSolids {
            guard mapping.count == mesh.edgeSegmentCount, mapping.allSatisfy({ $0 >= 0 && $0 < mesh.solids }) else {
                throw invalid("Embedded preview edge ownership is invalid.")
            }
        }
        if let parts = mesh.parts { try validatePartHierarchy(parts, solidCount: mesh.solids) }
        if let motion = mesh.assemblyMotion { try motion.validate(parts: mesh.parts ?? []) }
    }

    static func validatePartHierarchy(_ nodes: [PartNode], solidCount: Int) throws {
        guard nodes.count <= PartNode.maximumCount, (0...4_096).contains(solidCount) else { throw invalid("The parts hierarchy is too large.") }
        var pending = nodes.map { ($0, 0) }, identifiers = Set<String>(), owners = Set<Int>(), count = 0
        while let (node, depth) = pending.popLast() {
            count += 1
            guard count <= PartNode.maximumCount, depth <= PartNode.maximumDepth, validPartID(node.id), validPartName(node.name), node.isGroup || !node.solidIndices.isEmpty,
                  identifiers.insert(node.id).inserted else { throw invalid("The parts hierarchy contains invalid or duplicate items.") }
            if let color = node.color, !color.isValid {
                throw invalid("The saved parts hierarchy contains an invalid color.")
            }
            for solid in node.solidIndices {
                guard solid >= 0, solid < solidCount, owners.insert(solid).inserted else {
                    throw invalid("Each solid must belong to exactly one item in the parts hierarchy.")
                }
            }
            if let children = node.children {
                guard count + pending.count + children.count <= PartNode.maximumCount else { throw invalid("The parts hierarchy is too large.") }
                pending.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        guard owners == Set(0..<solidCount) else { throw invalid("The parts hierarchy must include every solid.") }
    }

    private static func validPartID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 1_024 && id.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private static func validPartName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 160 &&
            name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func validateModel(_ model: ModelSpec) throws {
        if let ids = model.reorganizePartIDs {
            guard ids.count <= 8_192, ids.allSatisfy(validPartID) else { throw invalid("The design contains invalid parts layout changes.") }
        }
        guard !model.title.isEmpty, model.title.count <= 160 else { throw invalid("A design needs a title of at most 160 characters.") }
        guard !model.summary.isEmpty, model.summary.count <= 6_000 else {
            throw invalid("A design needs a summary of at most 6,000 characters.")
        }
        guard model.units == "mm" else { throw invalid("A design's units must be millimeters.") }
        if let source = model.sourceSTEP, source.isEmpty || source.count > maximumSTEPBytes {
            throw invalid("Embedded STEP asset is empty or exceeds 512 MB.")
        }
        if let assets = model.inputAssets { try validateInputAssets(assets) }
        if let name = model.sourceName {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  name.utf8.count <= 256, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"),
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw invalid("A design source name must be a filename of at most 256 UTF-8 bytes, without a directory path or control characters.")
            }
        }
        guard !model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.script.utf8.count <= 200_000, !model.script.contains("\0") else {
            throw invalid("A CadQuery design must contain a nonempty program of at most 200,000 UTF-8 bytes without null characters.")
        }
    }

    /// Imported backend geometry is portable recipe input. Native validation
    /// remains the worker's job; this boundary checks names, kinds and storage.
    static func validateInputAssets(_ assets: [CADInputAsset]) throws {
        guard assets.count <= 256, Set(assets.map(\.id)).count == assets.count else {
            throw invalid("The design contains too many imported inputs or duplicate input IDs.")
        }
        var total = 0
        for asset in assets {
            guard validPartID(asset.id), CADInputAsset.supportedFormats.contains(asset.format),
                  !asset.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  asset.name.utf8.count <= 256, asset.name != ".", asset.name != "..",
                  !asset.name.contains("/"), !asset.name.contains("\\"),
                  asset.name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  !asset.data.isEmpty, asset.data.count <= maximumSTEPBytes,
                  asset.data.count <= maximumFileBytes - total else {
                throw invalid("An imported design input has an invalid ID, filename, format, or size.")
            }
            total += asset.data.count
        }
    }

    /// The event as a design can save it. Its values come from agents and the
    /// Mac's clock, which can step back, so LAD corrects them where it records
    /// the event: one that `validateTaskAudits` refuses would stop every save.
    static func savable(_ event: ProjectActivityEvent) -> ProjectActivityEvent {
        var event = event
        // Updates of an event carry the same ID and must still find it.
        if !validPartID(event.id) { event.id = SHA256.hexDigest(Data(event.id.utf8)) }
        if !event.date.timeIntervalSinceReferenceDate.isFinite { event.date = Date() }
        event.title = beginning(of: event.title.replacingOccurrences(of: "\0", with: ""), bytes: maximumActivityTitleBytes)
        if event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            event.title = event.category.replacingOccurrences(of: "_", with: " ").capitalized
        }
        event.durationSeconds = event.durationSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        event.input = event.input.map { beginning(of: $0, bytes: maximumActivityTextBytes) }
        event.output = event.output.map { beginning(of: $0, bytes: maximumActivityTextBytes) }
        if let files = event.files {
            var paths = Set<String>()
            let kept = files.filter { (try? validateActivityFileRecord($0)) != nil && paths.insert($0.path).inserted }
            event.files = kept.isEmpty ? nil : Array(kept.prefix(maximumActivityFiles))
        }
        return event
    }

    /// As much of the text's beginning as fits in `maximum` bytes of UTF-8.
    private static func beginning(of text: String, bytes maximum: Int) -> String {
        guard text.utf8.count > maximum else { return text }
        var end = text.utf8.index(text.startIndex, offsetBy: maximum)
        while end.samePosition(in: text.unicodeScalars) == nil { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }

    static func validateTaskAudits(_ audits: [ProjectTaskAudit], messages: [ChatMessage],
                                   validatedPrevious: [ProjectTaskAudit]? = nil, revisionIDs: Set<UUID> = []) throws {
        let statuses: Set<String> = ["running", "completed", "failed", "canceled", "interrupted"]
        let categories: Set<String> = ["tool", "command", "file_change", "web_search", "plan", "lifecycle", "validation", "diagnostic", "steering"]
        let userIDs = Set(messages.filter { $0.role == "user" }.map(\.id))
        guard audits.count <= maximumTasks, Set(audits.map(\.id)).count == audits.count else {
            throw invalid("Tool activity contains too many tasks or duplicate task IDs.")
        }
        let oldTasks = Dictionary(uniqueKeysWithValues: (validatedPrevious ?? []).map { ($0.id, $0) })
        func validMetadata(_ value: String) -> Bool {
            value.utf8.count <= 256 && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
        var totalEvents = 0
        for task in audits {
            if let client = task.externalClient {
                guard task.userMessageID == nil, task.additionalUserMessageIDs?.isEmpty ?? true,
                      !client.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !client.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      validMetadata(client.clientID), validMetadata(client.name),
                      client.version.map(validMetadata) ?? true,
                      let request = task.request, !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      request.utf8.count <= 1_000_000, !request.contains("\0") else {
                    throw invalid("The saved external tool task provenance is invalid.")
                }
            } else {
                guard let userID = task.userMessageID, userIDs.contains(userID),
                      task.request == nil, task.model != nil, task.reasoningEffort != nil else {
                    throw invalid("The saved tool task has an invalid initiating request.")
                }
            }
            if task.committedRevisionID != nil || task.commitKey != nil || task.commitArtifactID != nil {
                guard task.externalClient != nil, let revisionID = task.committedRevisionID, revisionIDs.contains(revisionID),
                      let key = task.commitKey, !key.isEmpty, key.utf8.count <= 128, validMetadata(key),
                      let artifactID = task.commitArtifactID, !artifactID.isEmpty, validMetadata(artifactID) else {
                    throw invalid("The saved external commit receipt is invalid.")
                }
            }
            guard statuses.contains(task.status),
                  task.startedAt.timeIntervalSinceReferenceDate.isFinite,
                  task.finishedAt.map({ $0.timeIntervalSinceReferenceDate.isFinite && $0 >= task.startedAt }) ?? true,
                  [task.model, task.reasoningEffort].compactMap({ $0 }).allSatisfy(validMetadata),
                  task.agent.map({ AgentVendor(rawValue: $0) != nil && task.externalClient == nil }) ?? true,
                  task.events.count <= maximumEvents - totalEvents,
                  Set(task.events.map(\.id)).count == task.events.count else {
                throw invalid("The saved tool task metadata is invalid.")
            }
            totalEvents += task.events.count
            if let additional = task.additionalUserMessageIDs {
                guard additional.count <= 10_000, Set(additional).count == additional.count,
                      !additional.contains(where: { $0 == task.userMessageID }), additional.allSatisfy(userIDs.contains) else {
                    throw invalid("A saved tool task has invalid supplemental message references.")
                }
            }
            if task.events == oldTasks[task.id]?.events { continue }
            let oldEvents = Dictionary(uniqueKeysWithValues: (oldTasks[task.id]?.events ?? []).map { ($0.id, $0) })
            for event in task.events where oldEvents[event.id] != event {
                guard validPartID(event.id), categories.contains(event.category), statuses.contains(event.status),
                      !event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      event.title.utf8.count <= maximumActivityTitleBytes, !event.title.contains("\0"),
                      event.date.timeIntervalSinceReferenceDate.isFinite,
                      event.durationSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
                      event.input.map({ $0.utf8.count <= maximumActivityTextBytes }) ?? true,
                      event.output.map({ $0.utf8.count <= maximumActivityTextBytes }) ?? true,
                      event.image.map({ $0.isSavable && event.category == "tool" &&
                          ProjectActivityEvent.savedImageTools.contains(event.title) }) ?? true else {
                    throw invalid("A saved tool activity event is invalid.")
                }
                if let files = event.files {
                    guard files.count <= maximumActivityFiles, Set(files.map(\.path)).count == files.count else {
                        throw invalid("A tool activity event contains too many source snapshots or duplicate paths.")
                    }
                    for file in files { try validateActivityFileRecord(file) }
                }
            }
        }
    }

    /// Checks a tool source snapshot as LAD records it. A saved snapshot's
    /// contents were checked then, so saving and opening check its record.
    static func validateActivityFile(_ file: ProjectActivityFile) throws {
        try validateActivityFileRecord(file)
        guard let text = String(data: file.data, encoding: .utf8), !text.contains("\0") else { throw invalidActivityFile }
        let prefix = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.hasPrefix("ISO-10303-21;"), !prefix.hasPrefix("DBRep_DrawableShape"),
              !prefix.hasPrefix("CASCADE Topology") else {
            throw invalid("Generated geometry cannot be stored as a tool source snapshot.")
        }
        if let json = try? JSONSerialization.jsonObject(with: file.data) as? [String: Any],
           json["vertices"] != nil, json["triangles"] != nil,
           json["stepPath"] != nil || json["topology"] != nil || json["triangleSolids"] != nil {
            throw invalid("Derived display data cannot be stored as a tool source snapshot.")
        }
    }

    private static func validateActivityFileRecord(_ file: ProjectActivityFile) throws {
        guard !file.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              file.name.utf8.count <= 256, file.name != ".", file.name != "..",
              !file.name.contains("/"), !file.name.contains("\\"),
              file.name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              !file.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              file.path.utf8.count <= 4_096,
              file.path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              ProjectActivityFile.supportedExtensions.contains((file.name as NSString).pathExtension.lowercased()),
              file.data.count <= ProjectActivityFile.maximumBytes else { throw invalidActivityFile }
    }

    private static var invalidActivityFile: LADError {
        invalid("A tool source snapshot must be a supported UTF-8 source or dependency text file of at most 2 MB.")
    }

    private static func validCoordinate(_ value: Double) -> Bool { value.isFinite && abs(value) <= coordinateLimit }
    private static func invalid(_ reason: String) -> LADError { .message("Invalid LAD design. \(reason)") }
}
