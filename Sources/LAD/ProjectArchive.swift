import CryptoKit
import Foundation

/// The on-disk representation stores each exact file payload once, regardless
/// of how many messages or revisions refer to it. Generated geometry is rebuilt
/// from the saved CAD program and never belongs to the archive. Design packages
/// store these same typed records in their sections.
enum ProjectArchive {
    static let formatVersion = 4
    private static let maximumAssetBytes = ProjectStore.maximumFileBytes

    /// What an asset key stands for. An activity image's bytes stay in its file.
    enum Asset: Equatable {
        case data(Data), image(ProjectActivityImage)

        var byteCount: Int {
            switch self {
            case .data(let data): return data.count
            case .image(let image): return image.byteCount
            }
        }

        func data() throws -> Data {
            switch self {
            case .data(let data): return data
            case .image(let image): return try image.data()
            }
        }
    }

    struct Snapshot {
        var metadata: Data
        var assets: [String: Asset]
    }

    /// Separate metadata from exact asset bytes without ever base64-encoding them.
    static func split(_ project: LADProject) throws -> Snapshot {
        var writer = AssetWriter()
        let archive = try document(project, writer: &writer)
        return Snapshot(metadata: try encoder().encode(archive), assets: writer.assets)
    }

    static func encode(_ project: LADProject) throws -> Data {
        var writer = AssetWriter()
        var archive = try document(project, writer: &writer)
        archive.assets = try writer.assets.mapValues { try $0.data() }
        let data = try encoder().encode(archive)
        guard data.count <= ProjectStore.maximumFileBytes else {
            throw invalid("File exceeds the 1,024 MB design limit.")
        }
        return data
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// The design without its assets, which go to the writer.
    private static func document(_ project: LADProject, writer: inout AssetWriter) throws -> Document {
        let messages = try project.messages.map { try ArchivedMessage($0, writer: &writer) }
        let revisions = try project.revisions.map { try ArchivedRevision($0, writer: &writer) }
        let taskAudits = try project.taskAudits?.map { try ArchivedTaskAudit($0, writer: &writer) }
        let queuedRequests = try project.queuedRequests?.map { try ArchivedQueuedRequest($0, writer: &writer) }
        let draftAttachments = try project.draftAttachments?.map { try ArchivedAttachment($0, writer: &writer) }
        let library = try project.library?.map { try ArchivedLibraryItem($0, writer: &writer) }
        let archive = Document(formatVersion: formatVersion, messages: messages,
                               revisions: revisions, selectedRevisionID: project.selectedRevisionID,
                               projectID: project.projectID, codexSettings: project.codexSettings,
                               projectName: project.projectName, showGrid: project.showGrid,
                               printVersionView: project.printVersionView, printLayoutView: project.printLayoutView,
                               projectionMode: project.projectionMode, displayMode: project.displayMode,
                               partsPaneFraction: project.partsPaneFraction,
                               recentPartColors: project.recentPartColors, projectMaterials: project.projectMaterials,
                               library: library, libraryExpandedFolderIDs: project.libraryExpandedFolderIDs,
                               saveNewCopiesLibrary: project.saveNewCopiesLibrary, taskAudits: taskAudits,
                               queuedRequests: queuedRequests, draftPrompt: project.draftPrompt,
                               draftAttachments: draftAttachments, queuePaused: project.queuePaused, assets: [:])
        return archive
    }

    static func decode(_ data: Data) throws -> LADProject {
        guard data.count <= ProjectStore.maximumFileBytes else {
            throw invalid("File exceeds the 1,024 MB design limit.")
        }
        return try restore(JSONDecoder().decode(Document.self, from: data))
    }

    /// Restores the application model with the archive's history limits, asset
    /// roles and reference checks. Package readers have already verified each
    /// asset's bytes against its hash, and pass the images only activity shows
    /// without their bytes.
    static func restore(_ archive: Document, images: [String: ProjectActivityImage] = [:], verifiedAssets: Bool = false) throws -> LADProject {
        guard archive.formatVersion == formatVersion else {
            throw invalid("Unsupported format version \(archive.formatVersion).")
        }
        guard archive.messages.count <= 10_000, archive.revisions.count <= 1_000,
              (archive.queuedRequests?.count ?? 0) <= 10_000,
              (archive.draftAttachments?.count ?? 0) <= SourceImport.maximumAttachmentCount,
              (archive.library?.count ?? 0) <= ProjectLibrary.maximumItems,
              archive.revisions.allSatisfy({ ($0.recipe.inputAssets?.count ?? 0) <= 256 }) else {
            throw invalid("Design contains too many revisions or messages.")
        }
        if let tasks = archive.taskAudits {
            guard tasks.count <= 10_000 else { throw invalid("Tool activity contains too many tasks.") }
            var events = 0
            for task in tasks {
                guard task.events.count <= 100_000 - events,
                      task.events.allSatisfy({ ($0.files?.count ?? 0) <= 64 }) else { throw invalid("Tool activity contains too many events or source snapshots.") }
                events += task.events.count
            }
        }
        var reader = try AssetReader(assets: archive.assets, images: images, verified: verifiedAssets)
        let messages = try archive.messages.map { try $0.restored(reader: &reader) }
        let revisions = try archive.revisions.map { try $0.restored(reader: &reader) }
        let taskAudits = try archive.taskAudits?.map { try $0.restored(reader: &reader) }
        let queuedRequests = try archive.queuedRequests?.map { try $0.restored(reader: &reader) }
        let draftAttachments = try archive.draftAttachments?.map { try $0.restored(reader: &reader) }
        let library = try archive.library?.map { try $0.restored(reader: &reader) }
        guard reader.usedAssets.count == archive.assets.count + images.count else {
            throw invalid("The design contains an unreferenced file asset.")
        }
        // The application uses its existing in-memory model. The disk format
        // version describes this archive, not the runtime snapshot structure.
        return LADProject(formatVersion: 1, messages: messages, revisions: revisions,
                          selectedRevisionID: archive.selectedRevisionID, projectID: archive.projectID,
                          codexSettings: archive.codexSettings, projectName: archive.projectName,
                          showGrid: archive.showGrid,
                          printVersionView: archive.printVersionView, printLayoutView: archive.printLayoutView,
                          projectionMode: archive.projectionMode,
                          displayMode: archive.displayMode, recentPartColors: archive.recentPartColors,
                          projectMaterials: archive.projectMaterials, library: library,
                          libraryExpandedFolderIDs: archive.libraryExpandedFolderIDs, saveNewCopiesLibrary: archive.saveNewCopiesLibrary,
                          taskAudits: taskAudits, queuedRequests: queuedRequests,
                          draftPrompt: archive.draftPrompt, draftAttachments: draftAttachments,
                          queuePaused: archive.queuePaused, partsPaneFraction: archive.partsPaneFraction ?? 0.75)
    }

    struct Document: Codable {
        var formatVersion: Int
        var messages: [ArchivedMessage]
        var revisions: [ArchivedRevision]
        var selectedRevisionID: UUID?
        var projectID: UUID?
        var codexSettings: CodexProjectSettings?
        var projectName: String?
        var showGrid: Bool?
        var printVersionView: Bool?
        var printLayoutView: Bool?
        var projectionMode: ViewportProjectionMode?
        var displayMode: ViewportDisplayMode?
        var partsPaneFraction: Double?
        var recentPartColors: [PartColor]?
        var projectMaterials: [PartMaterial]?
        var library: [ArchivedLibraryItem]?
        var libraryExpandedFolderIDs: [UUID]?
        var saveNewCopiesLibrary: Bool?
        var taskAudits: [ArchivedTaskAudit]?
        var queuedRequests: [ArchivedQueuedRequest]?
        var draftPrompt: String?
        var draftAttachments: [ArchivedAttachment]?
        var queuePaused: Bool?
        var assets: [String: Data]
    }

    /// A task's provenance and outcome, without its events.
    struct ArchivedTask: Codable, Equatable {
        var id: UUID
        var userMessageID: UUID?
        var startedAt: Date
        var finishedAt: Date?
        var agent: String?
        var model: String?
        var reasoningEffort: String?
        var status: String
        var additionalUserMessageIDs: [UUID]?
        var externalClient: ProjectExternalAgentIdentity?
        var requestAsset: String?
        var committedRevisionID: UUID?
        var commitKey: String?
        var commitArtifactID: String?

        /// An unchanged request keeps its stored asset without hashing it again.
        init(_ task: ProjectTaskAudit, reusing old: (task: ProjectTaskAudit, record: ArchivedTask)? = nil,
             writer: inout AssetWriter) throws {
            id = task.id; userMessageID = task.userMessageID
            startedAt = task.startedAt; finishedAt = task.finishedAt
            agent = task.agent; model = task.model; reasoningEffort = task.reasoningEffort; status = task.status
            additionalUserMessageIDs = task.additionalUserMessageIDs
            externalClient = task.externalClient
            if let old, old.task.request == task.request { requestAsset = old.record.requestAsset }
            else { requestAsset = try task.request.map { try writer.store(Data($0.utf8), role: .activity) } }
            committedRevisionID = task.committedRevisionID; commitKey = task.commitKey; commitArtifactID = task.commitArtifactID
        }

        var assetKeys: [String] { requestAsset.map { [$0] } ?? [] }
    }

    /// A task and its events, coded as one object.
    struct ArchivedTaskAudit: Codable {
        var task: ArchivedTask
        var events: [ArchivedActivityEvent]

        init(task: ArchivedTask, events: [ArchivedActivityEvent]) {
            self.task = task
            self.events = events
        }

        init(_ task: ProjectTaskAudit, writer: inout AssetWriter) throws {
            self.task = try ArchivedTask(task, writer: &writer)
            events = try task.events.map { try ArchivedActivityEvent($0, writer: &writer) }
        }

        /// The assets an open design has in memory.
        var textAssetKeys: [String] { task.assetKeys + events.flatMap(\.textAssetKeys) }

        private enum CodingKeys: String, CodingKey { case events }

        init(from decoder: Decoder) throws {
            task = try ArchivedTask(from: decoder)
            events = try decoder.container(keyedBy: CodingKeys.self).decode([ArchivedActivityEvent].self, forKey: .events)
        }

        func encode(to encoder: Encoder) throws {
            try task.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(events, forKey: .events)
        }

        func restored(reader: inout AssetReader) throws -> ProjectTaskAudit {
            ProjectTaskAudit(id: task.id, userMessageID: task.userMessageID, startedAt: task.startedAt, finishedAt: task.finishedAt,
                             agent: task.agent, model: task.model, reasoningEffort: task.reasoningEffort, status: task.status,
                             events: try events.map { try $0.restored(reader: &reader) },
                             additionalUserMessageIDs: task.additionalUserMessageIDs,
                             externalClient: task.externalClient,
                             request: try task.requestAsset.map { try reader.text($0, role: .activity) },
                             committedRevisionID: task.committedRevisionID, commitKey: task.commitKey,
                             commitArtifactID: task.commitArtifactID)
        }
    }

    struct ArchivedQueuedRequest: Codable, Equatable {
        var id: UUID
        var content: String
        var date: Date
        var attachments: [ArchivedAttachment]?
        var codexSettings: CodexProjectSettings?
        var capturedSources: [String: String]?
        var requestView: ProjectRequestView?
        var originRevisionID: UUID?

        /// Unchanged attachments keep their stored assets without hashing them again.
        init(_ request: ProjectQueuedRequest, reusing old: (request: ProjectQueuedRequest, record: ArchivedQueuedRequest)? = nil,
             writer: inout AssetWriter) throws {
            id = request.id; content = request.content; date = request.date
            if let old, old.request.attachments == request.attachments { attachments = old.record.attachments }
            else { attachments = try request.attachments?.map { try ArchivedAttachment($0, writer: &writer) } }
            codexSettings = request.codexSettings
            capturedSources = request.capturedSources
            requestView = request.requestView
            originRevisionID = request.originRevisionID
        }

        var assetKeys: [String] { attachments?.map(\.contentAsset) ?? [] }

        func restored(reader: inout AssetReader) throws -> ProjectQueuedRequest {
            ProjectQueuedRequest(id: id, content: content, date: date,
                attachments: try attachments?.map { try $0.restored(reader: &reader) }, codexSettings: codexSettings,
                capturedSources: capturedSources, requestView: requestView, originRevisionID: originRevisionID)
        }
    }

    struct ArchivedActivityEvent: Codable, Equatable {
        var id: String
        var date: Date
        var category: String
        var title: String
        var status: String
        var inputAsset: String?
        var outputAsset: String?
        var imageAsset: String?
        var durationSeconds: Double?
        var files: [ArchivedActivityFile]?

        /// Unchanged payloads keep their stored assets without hashing them again.
        init(_ event: ProjectActivityEvent, reusing old: (event: ProjectActivityEvent, record: ArchivedActivityEvent)? = nil,
             writer: inout AssetWriter) throws {
            id = event.id; date = event.date; category = event.category
            title = event.title; status = event.status; durationSeconds = event.durationSeconds
            if let old, old.event.input == event.input { inputAsset = old.record.inputAsset }
            else { inputAsset = try event.input.map { try writer.store(Data($0.utf8), role: .activity) } }
            if let old, old.event.output == event.output { outputAsset = old.record.outputAsset }
            else { outputAsset = try event.output.map { try writer.store(Data($0.utf8), role: .activity) } }
            if let old, old.event.image == event.image { imageAsset = old.record.imageAsset }
            else { imageAsset = try event.image.map { try writer.store($0) } }
            if let old, old.event.files == event.files { files = old.record.files }
            else { files = try event.files?.map { try ArchivedActivityFile($0, writer: &writer) } }
        }

        var assetKeys: [String] { textAssetKeys + (imageAsset.map { [$0] } ?? []) }
        /// The assets an open design has in memory.
        var textAssetKeys: [String] { [inputAsset, outputAsset].compactMap { $0 } + (files?.map(\.dataAsset) ?? []) }

        private enum CodingKeys: String, CodingKey {
            case id, date, category, title, status, inputAsset, outputAsset, imageAsset, durationSeconds, files
        }

        init(from decoder: Decoder) throws {
            try rejectFields(["input", "output", "image", "imageData", "preview", "stepData", "brepData"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            date = try values.decode(Date.self, forKey: .date)
            category = try values.decode(String.self, forKey: .category)
            title = try values.decode(String.self, forKey: .title)
            status = try values.decode(String.self, forKey: .status)
            inputAsset = try values.decodeIfPresent(String.self, forKey: .inputAsset)
            outputAsset = try values.decodeIfPresent(String.self, forKey: .outputAsset)
            imageAsset = try values.decodeIfPresent(String.self, forKey: .imageAsset)
            durationSeconds = try values.decodeIfPresent(Double.self, forKey: .durationSeconds)
            files = try values.decodeIfPresent([ArchivedActivityFile].self, forKey: .files)
        }

        func restored(reader: inout AssetReader) throws -> ProjectActivityEvent {
            ProjectActivityEvent(id: id, date: date, category: category, title: title, status: status,
                                 input: try inputAsset.map { try reader.text($0, role: .activity) },
                                 output: try outputAsset.map { try reader.text($0, role: .activity) },
                                 durationSeconds: durationSeconds,
                                 files: try files?.map { try $0.restored(reader: &reader) },
                                 image: try imageAsset.map { try reader.image($0) })
        }
    }

    struct ArchivedActivityFile: Codable, Equatable {
        var name: String
        var path: String
        var dataAsset: String

        init(_ file: ProjectActivityFile, writer: inout AssetWriter) throws {
            name = file.name; path = file.path
            dataAsset = try writer.store(file.data, role: .activityFile)
        }

        private enum CodingKeys: String, CodingKey { case name, path, dataAsset }

        init(from decoder: Decoder) throws {
            try rejectFields(["data", "content", "preview", "image", "topology"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            path = try values.decode(String.self, forKey: .path)
            dataAsset = try values.decode(String.self, forKey: .dataAsset)
        }

        func restored(reader: inout AssetReader) throws -> ProjectActivityFile {
            ProjectActivityFile(name: name, path: path, data: try reader.data(dataAsset, role: .activityFile))
        }
    }

    struct ArchivedInputAsset: Codable, Equatable {
        var id: String
        var name: String
        var format: String
        var dataAsset: String

        init(_ asset: CADInputAsset, writer: inout AssetWriter) throws {
            id = asset.id; name = asset.name; format = asset.format
            dataAsset = try writer.store(asset.data, role: .input)
        }

        private enum CodingKeys: String, CodingKey { case id, name, format, dataAsset }

        init(from decoder: Decoder) throws {
            try rejectFields(["data", "content", "preview", "topology"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            format = try values.decode(String.self, forKey: .format)
            dataAsset = try values.decode(String.self, forKey: .dataAsset)
        }

        func restored(reader: inout AssetReader) throws -> CADInputAsset {
            CADInputAsset(id: id, name: name, format: format, data: try reader.data(dataAsset, role: .input))
        }
    }

    struct ArchivedMessage: Codable, Equatable {
        var id: UUID
        var role: String
        var content: String
        var date: Date
        var attachments: [ArchivedAttachment]?
        var phase: String?
        var requestView: ProjectRequestView?
        var originRevisionID: UUID?
        var demonstrations: [ProjectDemonstration]?
        var libraryDocumentIDs: [UUID]?
        var agentContent: String?

        /// Unchanged attachments keep their stored assets without hashing them again.
        init(_ message: ChatMessage, reusing old: (message: ChatMessage, record: ArchivedMessage)? = nil,
             writer: inout AssetWriter) throws {
            id = message.id
            role = message.role
            content = message.content
            date = message.date
            if let old, old.message.attachments == message.attachments { attachments = old.record.attachments }
            else { attachments = try message.attachments?.map { try ArchivedAttachment($0, writer: &writer) } }
            phase = message.phase
            requestView = message.requestView
            originRevisionID = message.originRevisionID
            demonstrations = message.demonstrations
            libraryDocumentIDs = message.libraryDocumentIDs
            agentContent = message.agentContent
        }

        var assetKeys: [String] { attachments?.map(\.contentAsset) ?? [] }

        func restored(reader: inout AssetReader) throws -> ChatMessage {
            let sources = try attachments?.map { try $0.restored(reader: &reader) }
            return ChatMessage(id: id, role: role, content: content, date: date, attachments: sources, phase: phase, requestView: requestView,
                               originRevisionID: originRevisionID, demonstrations: demonstrations,
                               libraryDocumentIDs: libraryDocumentIDs, agentContent: agentContent)
        }
    }

    struct ArchivedAttachment: Codable, Equatable {
        var id: UUID
        var name: String
        var path: String
        var sha256: String
        var contentAsset: String
        var kind: String?

        init(_ attachment: SourceAttachment, writer: inout AssetWriter) throws {
            id = attachment.id
            name = attachment.name
            path = attachment.path
            sha256 = attachment.sha256
            kind = attachment.isImage ? "image" : nil
            contentAsset = try writer.store(attachment.data, role: attachment.isImage ? .image : .attachment)
            guard sha256 == contentAsset else {
                throw invalid("An attached source file failed its integrity check.")
            }
        }

        private enum CodingKeys: String, CodingKey { case id, name, path, sha256, contentAsset, kind }

        init(from decoder: Decoder) throws {
            try rejectFields(["content", "imageData"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            path = try values.decode(String.self, forKey: .path)
            sha256 = try values.decode(String.self, forKey: .sha256)
            contentAsset = try values.decode(String.self, forKey: .contentAsset)
            kind = try values.decodeIfPresent(String.self, forKey: .kind)
            guard kind == nil || kind == "image" else { throw invalid("An attachment has an unsupported payload kind.") }
        }

        func restored(reader: inout AssetReader) throws -> SourceAttachment {
            guard sha256 == contentAsset else {
                throw invalid("An attached source file has an inconsistent file reference.")
            }
            if kind == "image" {
                let data = try reader.data(contentAsset, role: .image)
                return SourceAttachment(id: id, name: name, path: path, content: "", sha256: sha256, imageData: data)
            }
            let content = try reader.text(contentAsset, role: .attachment)
            return SourceAttachment(id: id, name: name, path: path, content: content, sha256: sha256)
        }
    }

    /// A library folder or document. A document's bytes are an asset.
    struct ArchivedLibraryItem: Codable, Equatable {
        var id: UUID
        var parentID: UUID?
        var name: String
        var modifiedAt: Date
        var addedBy: ProjectLibraryContributor
        /// A document's asset; absent for a folder.
        var contentAsset: String?

        /// A document with unchanged bytes keeps its stored asset without
        /// hashing them again, also when it is renamed or moved.
        init(_ item: ProjectLibraryItem, reusing old: (item: ProjectLibraryItem, record: ArchivedLibraryItem)? = nil,
             writer: inout AssetWriter) throws {
            id = item.id; parentID = item.parentID; name = item.name; modifiedAt = item.modifiedAt; addedBy = item.addedBy
            if let old, let asset = old.record.contentAsset, old.item.sha256 == asset, item.sha256 == asset, item.data != nil {
                contentAsset = asset
            } else if let data = item.data {
                contentAsset = try writer.store(data, role: .library)
                guard contentAsset == item.sha256 else { throw invalid("A library document failed its integrity check.") }
            }
        }

        var assetKeys: [String] { contentAsset.map { [$0] } ?? [] }

        func restored(reader: inout AssetReader) throws -> ProjectLibraryItem {
            ProjectLibraryItem(id: id, parentID: parentID, name: name, modifiedAt: modifiedAt, addedBy: addedBy,
                               data: try contentAsset.map { try reader.data($0, role: .library) }, sha256: contentAsset)
        }
    }

    struct ArchivedModel: Codable, Equatable {
        var title: String
        var summary: String
        var units: String
        var sourceName: String?
        var reorganizePartIDs: [String]?

        init(_ model: ModelSpec) {
            title = model.title
            summary = model.summary
            units = model.units
            sourceName = model.sourceName
            reorganizePartIDs = model.reorganizePartIDs
        }

        private enum CodingKeys: String, CodingKey {
            case title, summary, units, sourceName, reorganizePartIDs
        }

        init(from decoder: Decoder) throws {
            try rejectFields(["nodes", "result", "script", "sourceSTEP", "inputAssets"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            title = try values.decode(String.self, forKey: .title)
            summary = try values.decode(String.self, forKey: .summary)
            units = try values.decode(String.self, forKey: .units)
            sourceName = try values.decodeIfPresent(String.self, forKey: .sourceName)
            reorganizePartIDs = try values.decodeIfPresent([String].self, forKey: .reorganizePartIDs)
        }
    }

    /// A revision's modeling instructions and provenance.
    struct ArchivedRecipe: Codable, Equatable {
        var id: UUID
        var model: ArchivedModel
        var date: Date
        var sourceSTEPAsset: String?
        var scriptAsset: String
        var inputAssets: [ArchivedInputAsset]?
        var runtime: CADRuntime?
        var userMessageID: UUID?
        var responseMessageID: UUID?
        var validatedHash: String?

        init(_ revision: ProjectRevision, writer: inout AssetWriter) throws {
            id = revision.id
            model = ArchivedModel(revision.model)
            date = revision.date
            sourceSTEPAsset = try revision.model.sourceSTEP.map { try writer.store($0, role: .step) }
            scriptAsset = try writer.store(Data(revision.model.script.utf8), role: .script)
            inputAssets = try revision.model.inputAssets?.map { try ArchivedInputAsset($0, writer: &writer) }
            runtime = revision.runtime
            userMessageID = revision.userMessageID
            responseMessageID = revision.responseMessageID
            validatedHash = revision.validatedHash
        }

        var assetKeys: [String] {
            [scriptAsset] + (sourceSTEPAsset.map { [$0] } ?? []) + (inputAssets?.map(\.dataAsset) ?? [])
        }

        private enum CodingKeys: String, CodingKey {
            case id, model, date, sourceSTEPAsset, scriptAsset, inputAssets, runtime, userMessageID, responseMessageID
            case validatedHash = "validated_hash"
        }

        init(from decoder: Decoder) throws {
            try rejectFields(["preview", "stepData", "stepAsset"], in: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            model = try values.decode(ArchivedModel.self, forKey: .model)
            date = try values.decode(Date.self, forKey: .date)
            sourceSTEPAsset = try values.decodeIfPresent(String.self, forKey: .sourceSTEPAsset)
            scriptAsset = try values.decode(String.self, forKey: .scriptAsset)
            inputAssets = try values.decodeIfPresent([ArchivedInputAsset].self, forKey: .inputAssets)
            runtime = try values.decodeIfPresent(CADRuntime.self, forKey: .runtime)
            userMessageID = try values.decodeIfPresent(UUID.self, forKey: .userMessageID)
            responseMessageID = try values.decodeIfPresent(UUID.self, forKey: .responseMessageID)
            validatedHash = try values.decodeIfPresent(String.self, forKey: .validatedHash)
        }
    }

    /// A revision's part organization, visibility, colors, materials and assembly pose.
    struct ArchivedParts: Codable, Equatable {
        var parts: [PartNode]?
        var partLayout: PartLayout?
        var hiddenSolids: [Int]?
        var partColors: [String: PartColor]?
        var partMaterials: [String: PartMaterial]?
        var jointPositions: [String: Double]?

        init(_ revision: ProjectRevision) throws {
            if let semanticParts = revision.parts ?? revision.preview?.parts {
                parts = semanticParts
            } else if let preview = revision.preview {
                guard (0...4_096).contains(preview.solids) else {
                    throw invalid("The saved design contains too many solids.")
                }
                parts = (0..<preview.solids).map {
                    PartNode(id: "solid/\($0)", name: "Part \($0 + 1)", solidIndices: [$0])
                }
            }
            partLayout = revision.partLayout ?? parts.map { PartLayout(nodes: $0) }
            hiddenSolids = revision.hiddenSolids
            partColors = revision.partColors
            partMaterials = revision.partMaterials
            jointPositions = revision.jointPositions
        }
    }

    /// A revision's recipe, parts and optional name, coded as one object.
    struct ArchivedRevision: Codable {
        var recipe: ArchivedRecipe
        var parts: ArchivedParts
        var name: String?

        init(recipe: ArchivedRecipe, parts: ArchivedParts, name: String?) {
            self.recipe = recipe
            self.parts = parts
            self.name = name
        }

        init(_ revision: ProjectRevision, writer: inout AssetWriter) throws {
            recipe = try ArchivedRecipe(revision, writer: &writer)
            parts = try ArchivedParts(revision)
            name = revision.name
        }

        private enum CodingKeys: String, CodingKey { case name }

        init(from decoder: Decoder) throws {
            recipe = try ArchivedRecipe(from: decoder)
            parts = try ArchivedParts(from: decoder)
            name = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .name)
        }

        func encode(to encoder: Encoder) throws {
            try recipe.encode(to: encoder)
            try parts.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encodeIfPresent(name, forKey: .name)
        }

        func restored(reader: inout AssetReader) throws -> ProjectRevision {
            let model = recipe.model
            let restoredModel = ModelSpec(title: model.title, summary: model.summary, units: model.units,
                                          script: try reader.text(recipe.scriptAsset, role: .script),
                                          sourceSTEP: try recipe.sourceSTEPAsset.map { try reader.data($0, role: .step) },
                                          sourceName: model.sourceName, reorganizePartIDs: model.reorganizePartIDs,
                                          inputAssets: try recipe.inputAssets?.map { try $0.restored(reader: &reader) })
            var revision = ProjectRevision(id: recipe.id, model: restoredModel, date: recipe.date,
                                          preview: nil, partLayout: parts.partLayout,
                                          hiddenSolids: parts.hiddenSolids)
            revision.parts = parts.parts
            revision.runtime = recipe.runtime
            revision.userMessageID = recipe.userMessageID
            revision.responseMessageID = recipe.responseMessageID
            revision.partColors = parts.partColors
            revision.partMaterials = parts.partMaterials
            revision.name = name
            revision.validatedHash = recipe.validatedHash
            revision.jointPositions = parts.jointPositions
            return revision
        }
    }

    enum AssetRole: Equatable {
        case attachment, image, script, step, input, activity, activityFile, activityImage, library

        var maximumBytes: Int {
            switch self {
            case .attachment: return SourceImport.maximumFileBytes
            case .image: return SourceImport.maximumImageFileBytes
            case .script: return 200_000
            case .step: return ProjectStore.maximumSTEPBytes
            case .input: return ProjectStore.maximumSTEPBytes
            case .activity: return ProjectStore.maximumActivityTextBytes
            case .activityFile: return ProjectActivityFile.maximumBytes
            case .activityImage: return ProjectActivityEvent.maximumImageBytes
            case .library: return ProjectLibrary.maximumDocumentBytes
            }
        }
    }

    struct AssetWriter {
        var assets: [String: Asset] = [:]
        private var totalAssetBytes = 0

        mutating func store(_ bytes: Data, role: AssetRole) throws -> String {
            try validateSize(bytes.count, role: role)
            let key = SHA256.hexDigest(bytes)
            if case .data(let existing) = assets[key], existing != bytes {
                throw invalid("File assets have conflicting integrity hashes.")
            }
            try add(.data(bytes), key: key)
            return key
        }

        mutating func store(_ image: ProjectActivityImage) throws -> String {
            try validateSize(image.byteCount, role: .activityImage)
            if assets[image.sha256] == nil { try add(.image(image), key: image.sha256) }
            return image.sha256
        }

        private mutating func add(_ asset: Asset, key: String) throws {
            if assets[key] == nil { try addBytes(asset.byteCount, to: &totalAssetBytes, limit: maximumAssetBytes) }
            assets[key] = asset
        }
    }

    struct AssetReader {
        var assets: [String: Data]
        var images: [String: ProjectActivityImage]
        var usedAssets: Set<String> = []
        private var decodedText: [String: String] = [:]

        init(assets: [String: Data], images: [String: ProjectActivityImage] = [:], verified: Bool = false) throws {
            var total = 0
            for image in images.values { try addBytes(image.byteCount, to: &total, limit: maximumAssetBytes) }
            for (key, bytes) in assets {
                try addBytes(bytes.count, to: &total, limit: maximumAssetBytes)
                guard validKey(key), verified || SHA256.hexDigest(bytes) == key else {
                    throw invalid("A saved file asset failed its integrity check.")
                }
            }
            self.assets = assets
            self.images = images
        }

        /// An activity image. One that something else in the design needs too
        /// is in memory anyway, and shares it.
        mutating func image(_ key: String) throws -> ProjectActivityImage {
            if let image = images[key] {
                try validateSize(image.byteCount, role: .activityImage)
                usedAssets.insert(key)
                return image
            }
            let image = ProjectActivityImage(try data(key, role: .activityImage))
            images[key] = image
            return image
        }

        mutating func data(_ key: String, role: AssetRole) throws -> Data {
            guard validKey(key), let bytes = assets[key] else {
                throw invalid("A saved file reference is invalid or missing.")
            }
            try validateSize(bytes.count, role: role)
            usedAssets.insert(key)
            return bytes
        }

        mutating func text(_ key: String, role: AssetRole) throws -> String {
            let bytes = try data(key, role: role)
            // Validate each reference's role, but decode shared text once.
            // Data and String then retain copy-on-write storage across history.
            if let cached = decodedText[key] { return cached }
            guard let text = String(exactUTF8: bytes) else {
                throw invalid("A saved source file is not valid UTF-8 text.")
            }
            decodedText[key] = text
            return text
        }
    }

    private static func validateSize(_ count: Int, role: AssetRole) throws {
        guard (count > 0 || role == .activity || role == .activityFile), count <= role.maximumBytes else {
            throw invalid("A saved file asset is empty or exceeds its size limit.")
        }
    }

    private static func addBytes(_ count: Int, to total: inout Int, limit: Int) throws {
        guard count <= limit - total else { throw invalid("Saved file assets exceed the 1,024 MB design limit.") }
        total += count
    }

    private static func validKey(_ key: String) -> Bool {
        let bytes = key.utf8
        return bytes.count == 64 && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct FieldKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private static func rejectFields(_ names: [String], in decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: FieldKey.self)
        guard !names.contains(where: { values.contains(FieldKey(stringValue: $0)) }) else {
            throw invalid("This design contains inline file or display data instead of asset references.")
        }
    }

    private static func invalid(_ reason: String) -> LADError { .message("Invalid LAD design. \(reason)") }
}
