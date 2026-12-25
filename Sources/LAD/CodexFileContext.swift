import CryptoKit
import Foundation

extension Date {
    /// How every file and tool result for an agent writes a date, so that one
    /// moment has the same text in all of them. `ISO8601DateFormatter` can
    /// round it up to the next second.
    var agentText: String { formatted(.iso8601) }
}

/// Only these references belong in a Codex request. Complete design contents
/// remain in private local files for Codex to inspect.
struct CodexSourceReference: Codable, Sendable {
    var name: String
    var path: String
    var readPath: String
    var sha256: String
    var byteCount: Int
    /// The saved attachment a source snapshot comes from, as the
    /// conversation file names it.
    var attachmentID: UUID? = nil
}

/// Complete image history is indexed locally, so a reference to an older log
/// image remains usable without replaying all historical media to the model.
struct CodexImageReference: Codable, Sendable {
    struct File: Codable, Sendable {
        var name: String
        var path: String
        /// Absent for an image that is not staged.
        var readPath: String?
        var sha256: String
        var byteCount: Int
    }
    var attachmentID: UUID
    var messageID: UUID?
    /// user for the user's images, including the current request's;
    /// assistant for those a response attached.
    var messageRole: String
    var messageDate: Date?
    var isCurrent: Bool
    /// False for an older image that `maximumImageBytes` leaves out.
    var isStaged: Bool
    var file: File
}

/// Native topology indices are meaningful only in this immutable origin recipe.
/// The JSON and required input bytes remain local references, never prompt text.
struct CodexRequestViewFile: Codable, Sendable {
    var requestView: ProjectRequestView
    /// Staged only for a selection, whose native indices belong to that recipe.
    var originRecipeStatus: String?
    var originModel: CodexSourceReference?
    var originGeometryInputsManifestPath: String?
    var originMatchesCurrent: Bool
}

struct CodexRequestViewHistoryReference: Codable, Sendable {
    var messageID: UUID
    var messageDate: Date
    var requestViewID: UUID
    var revisionID: UUID
    var hasSelection: Bool
    var requestViewPath: String
}

/// One saved conversation message, a line of the staged conversation file.
/// Attachment and request view IDs match those in the other manifests.
struct CodexConversationRecord: Codable, Sendable {
    struct Attachment: Codable, Sendable {
        var id: UUID
        var name: String
        /// The original location, which a newer snapshot of the same file shares.
        var path: String
    }
    var id: UUID
    var date: Date
    var role: String
    var phase: String?
    var content: String
    var attachments: [Attachment]?
    var requestViewID: UUID?

    init(_ message: ChatMessage) {
        id = message.id; date = message.date; role = message.role; phase = message.phase
        content = message.agentContent ?? message.content
        attachments = message.attachments.map { $0.map { Attachment(id: $0.id, name: $0.name, path: $0.path) } }
        requestViewID = message.requestView?.id
    }
}

/// A demonstration saved with an earlier response. The resolved
/// demonstration stays in its own local file.
struct CodexDemonstrationReference: Codable, Sendable {
    var responseMessageID: UUID
    /// Its ID among the response's demonstrations; absent for the default one.
    var demonstrationID: String?
    var messageDate: Date
    var revisionID: UUID
    var title: String
    var stepCount: Int
    var duration: Double
    var scriptedAspects: [ProjectDemonstrationAspect]
    var demonstrationPath: String
}

/// The geometry inputs of the versions one request refers to. Most versions of
/// a design have the same ones, so each distinct input is hashed once and each
/// of its files written once, however many messages need it.
final class CodexGeometryInputs {
    private var digests: [Int: [(data: Data, digest: String)]] = [:]
    private var paths: [String: String] = [:]
    /// How much was hashed, for regression tests.
    private(set) var hashedBytes = 0

    /// What the agent knows an input by. The saved input itself is trusted.
    func digest(of data: Data) throws -> String {
        // Versions mostly share an input's storage, which needs no comparing.
        if let known = digests[data.count]?.first(where: { $0.data == data }) { return known.digest }
        try Task.checkCancellation()
        let digest = SHA256.hexDigest(data)
        hashedBytes += data.count
        digests[data.count, default: []].append((data, digest))
        return digest
    }

    /// Stages an input of a version a selection was made on.
    func stage(_ data: Data, format: String, in workspace: CADAgentWorkspace) throws -> (path: String, digest: String) {
        let digest = try digest(of: data)
        let path = "context/origin-assets/\(digest).\(format)"
        if let staged = paths[path] { return (staged, digest) }
        try Task.checkCancellation()
        // Information added to a running request finds the files staged before
        // it, which the agent could have changed meanwhile.
        let url: URL
        if let existing = try? workspace.read(path, maximumBytes: data.count), existing == data {
            url = try workspace.url(path)
        } else { url = try workspace.write(data, path: path) }
        paths[path] = url.path
        return (url.path, digest)
    }
}

struct CodexFileContext: Sendable {
    private static let maximumContextBytes = 256_000_000
    /// The images one request stages, each distinct one counted once. It is
    /// more than a request's own images may total, and a quarter of what a
    /// design may hold.
    static let maximumImageBytes = 256_000_000
    var currentModelPath: String?
    var sources: [CodexSourceReference]
    /// Bounded metadata for images attached to the current request.
    var images: [CodexSourceReference] = []
    /// Complete local index for current and historical image occurrences.
    var imageManifestPath: String? = nil
    /// Only images attached to this request become visual input items. Older
    /// images remain available as local references without replaying media.
    var currentImagePaths: [String] = []
    var partLayoutPath: String? = nil
    var inputAssetsPath: String? = nil
    var requestView: ProjectRequestView? = nil
    var requestViewPath: String? = nil
    var requestViewOriginMatchesCurrent = false
    var requestViewManifestPath: String? = nil
    var demonstrationManifestPath: String? = nil
    /// The saved conversation before this request; absent when it has none.
    var conversationPath: String? = nil

    /// The conversation an agent receives: progress updates stay in the
    /// design's saved conversation only.
    static func savedConversation(_ history: [ChatMessage]) -> [ChatMessage] {
        history.filter { $0.role != "assistant" || $0.phase != "commentary" }
    }

    static func prepare(current: ModelSpec?, history: [ChatMessage], attachments: [SourceAttachment], directory: URL,
                        partLayout: PartLayout? = nil, requestView: ProjectRequestView? = nil,
                        requestViewModel: ModelSpec? = nil, revisionModels: [UUID: ModelSpec] = [:],
                        maximumImageBytes: Int = maximumImageBytes,
                        inputs: CodexGeometryInputs = CodexGeometryInputs()) throws -> CodexFileContext {
        let manager = FileManager.default
        let context = directory.appendingPathComponent("context", isDirectory: true)
        try manager.createDirectory(at: context, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: context.path)

        func write(_ data: Data, to url: URL) throws {
            try Task.checkCancellation()
            guard manager.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw LADError.message("Could not stage a local design reference.")
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        var modelPath: String?
        if var model = current {
            // Stage the complete CAD program as a file reference. Binary CAD
            // geometry stays with LAD's worker; programs use imported_model.
            model.sourceSTEP = nil
            model.inputAssets = nil
            let url = context.appendingPathComponent("current-model.json")
            try write(encoder.encode(model), to: url)
            modelPath = url.path
        }

        var selected: [SourceAttachment] = []
        var seen = Set<String>(), bytes = 0
        let candidates = attachments + history.reversed().flatMap { ($0.attachments ?? []).reversed() }
        for source in candidates where !source.isImage {
            // Mark a path before applying the budget: skipping a newer version
            // must never resurrect an obsolete snapshot of that same source.
            guard seen.insert(source.path).inserted else { continue }
            let count = source.byteCount
            guard selected.count < SourceImport.maximumFiles,
                  count <= SourceImport.maximumTotalBytes - bytes else { continue }
            bytes += count
            selected.append(source)
        }

        var references: [CodexSourceReference] = []
        if !selected.isEmpty {
            let sources = context.appendingPathComponent("sources", isDirectory: true)
            try manager.createDirectory(at: sources, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sources.path)
            for (index, source) in selected.enumerated() {
                // User filenames are provenance only. Fixed numbered basenames
                // prevent traversal, collisions and control characters in paths.
                let ext = SourceImport.supportedExtensions.contains(source.fileExtension) ? source.fileExtension : "txt"
                let filename = String(format: "source-%03d.%@", index + 1, ext)
                let url = sources.appendingPathComponent(filename)
                let data = source.data
                try write(data, to: url)
                let reference = CodexSourceReference(name: source.name, path: source.path, readPath: url.path, sha256: source.sha256,
                                                     byteCount: data.count, attachmentID: source.id)
                references.append(reference)
            }
        }

        let currentImages = attachments.filter(\.isImage)
        let historicalImages = history.flatMap { message in
            (message.attachments ?? []).filter(\.isImage).map { (attachment: $0, message: message) }
        }
        var currentImageReferences: [CodexSourceReference] = []
        var imageManifestPath: String?
        if !currentImages.isEmpty || !historicalImages.isEmpty {
            let folder = context.appendingPathComponent("images", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            // Saved and attached images were checked when they were added.
            var stagedPaths: [String: String] = [:]
            var stagedBytes = 0
            func stage(_ image: SourceAttachment) throws -> String {
                let url = folder.appendingPathComponent("image-\(image.sha256).\(image.fileExtension)")
                try write(image.data, to: url)
                stagedBytes += image.byteCount
                stagedPaths[image.sha256] = url.path
                return url.path
            }
            // The request's own images always, then the conversation's from the
            // newest, as they fit. The manifest names those left out.
            for image in currentImages {
                let path = try stagedPaths[image.sha256] ?? stage(image)
                currentImageReferences.append(CodexSourceReference(name: image.name, path: image.path, readPath: path,
                                                                   sha256: image.sha256, byteCount: image.byteCount))
            }
            for (image, _) in historicalImages.reversed()
            where stagedPaths[image.sha256] == nil && image.byteCount <= maximumImageBytes - stagedBytes {
                _ = try stage(image)
            }
            func reference(_ image: SourceAttachment, message: ChatMessage?) -> CodexImageReference {
                let path = stagedPaths[image.sha256]
                return CodexImageReference(attachmentID: image.id, messageID: message?.id, messageRole: message?.role ?? "user",
                    messageDate: message?.date, isCurrent: message == nil, isStaged: path != nil,
                    file: .init(name: image.name, path: image.path, readPath: path, sha256: image.sha256, byteCount: image.byteCount))
            }
            let manifest = currentImages.map { reference($0, message: nil) }
                + historicalImages.map { reference($0.attachment, message: $0.message) }
            let data = try encoder.encode(manifest)
            guard data.count <= maximumContextBytes else {
                throw LADError.message("The image reference index exceeds the design limit.")
            }
            let url = context.appendingPathComponent("images.json")
            try write(data, to: url)
            imageManifestPath = url.path
        }
        var layoutPath: String?
        if let partLayout {
            let url = context.appendingPathComponent("parts-layout.json")
            try write(encoder.encode(partLayout), to: url)
            layoutPath = url.path
        }
        var assetsPath: String?
        if let assets = current?.inputAssets, !assets.isEmpty {
            // Each input's format names its staged file.
            try ProjectStore.validateInputAssets(assets)
            let folder = context.appendingPathComponent("geometry-inputs", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var stored = [String: String]()
            var manifest = [[String: String]]()
            for (index, asset) in assets.enumerated() {
                let digest = try inputs.digest(of: asset.data)
                let readPath: String
                if let existing = stored[digest] { readPath = existing }
                else {
                    let url = folder.appendingPathComponent(String(format: "input-%03d.%@", index + 1, asset.format))
                    try write(asset.data, to: url)
                    stored[digest] = url.path
                    readPath = url.path
                }
                manifest.append(["id": asset.id, "name": asset.name, "format": asset.format, "readPath": readPath,
                                 "sha256": digest, "byteCount": String(asset.data.count)])
            }
            let url = context.appendingPathComponent("geometry-inputs.json")
            try write(JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]), to: url)
            assetsPath = url.path
        }
        var files = CodexFileContext(currentModelPath: modelPath, sources: references, images: currentImageReferences,
                                     imageManifestPath: imageManifestPath, currentImagePaths: currentImageReferences.map(\.readPath),
                                     partLayoutPath: layoutPath, inputAssetsPath: assetsPath)
        let conversation = savedConversation(history)
        if !conversation.isEmpty {
            let encoder = Self.encoder
            var data = Data()
            for message in conversation {
                try Task.checkCancellation()
                data.append(try encoder.encode(CodexConversationRecord(message)))
                data.append(0x0A)
            }
            let url = context.appendingPathComponent("conversation.jsonl")
            try write(data, to: url)
            files.conversationPath = url.path
        }
        let workspace = try CADAgentWorkspace(directory: directory)
        var origins: [UUID: Origin] = [:]
        func stage(_ view: ProjectRequestView, in folder: String, originFolder: String) throws -> (path: String, originMatchesCurrent: Bool) {
            var origin = origins[view.revisionID]
                ?? Origin(model: (view.revisionID == requestView?.revisionID ? requestViewModel : nil) ?? revisionModels[view.revisionID],
                          current: current, folder: originFolder)
            let path = try stageRequestView(view, origin: &origin, workspace: workspace, folder: folder, inputs: inputs)
            origins[view.revisionID] = origin
            return (path, origin.matchesCurrent)
        }
        if let requestView {
            let staged = try stage(requestView, in: "context", originFolder: "context")
            files.requestView = requestView
            files.requestViewPath = staged.path
            files.requestViewOriginMatchesCurrent = staged.originMatchesCurrent
        }
        var historical: [CodexRequestViewHistoryReference] = []
        for message in history {
            guard let view = message.requestView else { continue }
            let staged = try stage(view, in: "context/request-views/\(message.id.uuidString)",
                                   originFolder: "context/request-view-origins/\(view.revisionID.uuidString)")
            historical.append(CodexRequestViewHistoryReference(messageID: message.id, messageDate: message.date,
                requestViewID: view.id, revisionID: view.revisionID, hasSelection: view.hasSelection, requestViewPath: staged.path))
        }
        if !historical.isEmpty {
            files.requestViewManifestPath = try workspace.write(try Self.encoder.encode(historical), path: "context/request-views.json").path
        }
        var demonstrations: [CodexDemonstrationReference] = []
        for message in history where message.role == "assistant" {
            for (index, demonstration) in (message.demonstrations ?? []).enumerated() {
                try Task.checkCancellation()
                let path = try workspace.write(try Self.encoder.encode(demonstration),
                                               path: "context/demonstrations/\(message.id.uuidString)-\(index).json").path
                demonstrations.append(CodexDemonstrationReference(responseMessageID: message.id, demonstrationID: demonstration.id,
                    messageDate: message.date, revisionID: demonstration.revisionID, title: demonstration.title,
                    stepCount: demonstration.steps.count, duration: demonstration.duration,
                    scriptedAspects: demonstration.scriptedAspects, demonstrationPath: path))
            }
        }
        if !demonstrations.isEmpty {
            files.demonstrationManifestPath = try workspace.write(try Self.encoder.encode(demonstrations),
                                                                  path: "context/demonstrations.json").path
        }
        return files
    }

    /// The version that request views were captured on. Its recipe is staged
    /// once, with the first of them that has a selection.
    private struct Origin {
        let model: ModelSpec?
        let matchesCurrent: Bool
        let folder: String
        var recipe: CodexSourceReference?
        var inputsPath: String?

        init(model: ModelSpec?, current: ModelSpec?, folder: String) {
            self.model = model
            self.folder = folder
            matchesCurrent = model != nil && model == current
        }

        mutating func stageRecipe(in workspace: CADAgentWorkspace, inputs: CodexGeometryInputs) throws {
            guard recipe == nil, var model else { return }
            var records: [[String: String]] = []
            func stageInput(_ data: Data, name: String, format: String, id: String?, binding: String) throws {
                guard !data.isEmpty, data.count <= ProjectStore.maximumSTEPBytes else {
                    throw LADError.message("A selected design's required geometry input exceeds the storage limit.")
                }
                let staged = try inputs.stage(data, format: format, in: workspace)
                var record = ["name": name, "format": format, "readPath": staged.path,
                              "sha256": staged.digest, "byteCount": String(data.count), "programBinding": binding]
                if let id { record["id"] = id }
                records.append(record)
            }
            if let source = model.sourceSTEP {
                try stageInput(source, name: model.sourceName ?? "source.step", format: "step", id: nil, binding: "imported_model")
            }
            for asset in model.inputAssets ?? [] {
                try stageInput(asset.data, name: asset.name, format: asset.format, id: asset.id, binding: "imported_assets[assetID]")
            }
            model.sourceSTEP = nil
            model.inputAssets = nil
            if !records.isEmpty {
                let data = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys, .withoutEscapingSlashes])
                inputsPath = try workspace.write(data, path: folder + "/origin-geometry-inputs.json").path
            }
            let bytes = try encoder.encode(model)
            let url = try workspace.write(bytes, path: folder + "/origin-model.json")
            recipe = CodexSourceReference(name: "origin-model.json", path: url.path, readPath: url.path,
                                          sha256: SHA256.hexDigest(bytes), byteCount: bytes.count)
        }
    }

    /// Stages the view of information added to a running request in a folder
    /// of its own. It never rebuilds geometry or changes the worker's current
    /// design inputs.
    static func stageRequestView(_ requestView: ProjectRequestView, originModel: ModelSpec?, directory: URL, folder: String,
                                 inputs: CodexGeometryInputs = CodexGeometryInputs()) throws -> String {
        var origin = Origin(model: originModel, current: nil, folder: folder)
        return try stageRequestView(requestView, origin: &origin, workspace: CADAgentWorkspace(directory: directory),
                                    folder: folder, inputs: inputs)
    }

    private static func stageRequestView(_ requestView: ProjectRequestView, origin: inout Origin, workspace: CADAgentWorkspace,
                                         folder: String, inputs: CodexGeometryInputs) throws -> String {
        try Task.checkCancellation()
        try requestView.validate()
        if requestView.hasSelection { try origin.stageRecipe(in: workspace, inputs: inputs) }
        let status = requestView.hasSelection ? (origin.model == nil ? "unavailable" : "available") : nil
        let file = CodexRequestViewFile(requestView: requestView, originRecipeStatus: status,
                                        originModel: requestView.hasSelection ? origin.recipe : nil,
                                        originGeometryInputsManifestPath: requestView.hasSelection ? origin.inputsPath : nil,
                                        originMatchesCurrent: origin.matchesCurrent)
        return try workspace.write(try encoder.encode(file), path: folder + "/request-view.json").path
    }

    /// Encodes every file for the agent.
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.agentText)
        }
        return encoder
    }
}
