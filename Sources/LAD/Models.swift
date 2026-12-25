import Foundation

struct ModelSpec: Codable, Sendable, Equatable {
    var title: String
    var summary: String
    var units: String
    var script: String
    /// Original exact geometry exposed to CadQuery programs as `imported_model`.
    var sourceSTEP: Data? = nil
    var sourceName: String? = nil
    /// Existing user placements may change only when explicitly requested.
    var reorganizePartIDs: [String]? = nil
    /// Portable inputs required by imported_assets in the saved CAD program.
    var inputAssets: [CADInputAsset]? = nil

    static let bracket = ModelSpec(
        title: "Mounting bracket",
        summary: "An 80 × 50 mm mounting bracket with a 40 mm upright, four 6 mm mounting holes, and a 16 mm cable opening. All dimensions are in millimeters.",
        units: "mm",
        script: """
        import cadquery as cq

        base = cq.Workplane("XY").box(80, 50, 6, centered=(True, True, False)).val()
        wall = cq.Workplane("XY").box(80, 6, 40, centered=(True, True, False)).val().translate((0, 22, 0))
        body = base.fuse(wall).clean()
        hole = cq.Solid.makeCylinder(3, 10)
        holes = [hole.translate(position) for position in [(-28, -14, -2), (28, -14, -2), (-28, 8, -2), (28, 8, -2)]]
        opening = cq.Solid.makeCylinder(8, 12).rotate((0, 0, 0), (1, 0, 0), 90).translate((0, 28, 25))
        result = body.cut(*holes, opening).clean()
        """
    )

    private enum CodingKeys: String, CodingKey {
        case title, summary, units, script, sourceSTEP, sourceName, reorganizePartIDs, inputAssets
    }
}

extension ModelSpec {
    init(from decoder: Decoder) throws {
        enum UnsupportedFields: String, CodingKey { case nodes, result }
        let unsupported = try decoder.container(keyedBy: UnsupportedFields.self)
        guard !unsupported.contains(.nodes), !unsupported.contains(.result) else {
            throw LADError.message("Feature graphs are unsupported. A design must contain a complete CadQuery program.")
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        summary = try values.decode(String.self, forKey: .summary)
        units = try values.decode(String.self, forKey: .units)
        script = try values.decode(String.self, forKey: .script)
        sourceSTEP = try values.decodeIfPresent(Data.self, forKey: .sourceSTEP)
        sourceName = try values.decodeIfPresent(String.self, forKey: .sourceName)
        reorganizePartIDs = try values.decodeIfPresent([String].self, forKey: .reorganizePartIDs)
        inputAssets = try values.decodeIfPresent([CADInputAsset].self, forKey: .inputAssets)
    }
}

struct PartNode: Codable, Sendable, Identifiable, Equatable {
    /// Levels of folders a part can be inside.
    static let maximumDepth = 32
    /// Parts and folders of a design.
    static let maximumCount = 8_192

    var id: String
    var name: String
    var solidIndices: [Int]
    var children: [PartNode]? = nil
    /// sRGB color and opacity for this node's own solids.
    var color: PartColor? = nil

    var isGroup: Bool { children != nil }
    var allSolidIndices: Set<Int> {
        Set(solidIndices).union((children ?? []).flatMap { $0.allSolidIndices })
    }
    var allNodeIDs: Set<String> { Set([id]).union((children ?? []).flatMap { $0.allNodeIDs }) }
    var flattened: [PartNode] { [self] + (children ?? []).flatMap(\.flattened) }
}

/// Decoding counts the levels itself: parts in a design or build result can be
/// nested so deeply that reading them all, only to refuse them afterwards,
/// would exhaust a background thread's stack.
extension PartNode {
    init(from decoder: Decoder) throws { try self.init(from: decoder, depth: 0) }

    private init(from decoder: Decoder, depth: Int) throws {
        guard depth <= Self.maximumDepth else {
            throw LADError.message("Invalid LAD design. The parts hierarchy is nested too deeply.")
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        solidIndices = try values.decode([Int].self, forKey: .solidIndices)
        color = try values.decodeIfPresent(PartColor.self, forKey: .color)
        guard values.contains(.children), try !values.decodeNil(forKey: .children) else { return }
        var items = try values.nestedUnkeyedContainer(forKey: .children), nodes = [PartNode]()
        while !items.isAtEnd { nodes.append(try PartNode(from: items.superDecoder(), depth: depth + 1)) }
        children = nodes
    }
}

struct CADRuntime: Codable, Sendable, Equatable {
    var python: String
    var cadquery: String
    var ocp: String
}

/// Display geometry for one build. Bulk arrays are packed: SceneKit uploads
/// Float32 attributes, and the worker publishes them as binary sections beside
/// its JSON metadata (see `PreviewMeshBuffers`). They are never encoded.
struct PreviewMesh: Codable, Sendable {
    /// Vertex coordinates, xyz per vertex.
    var positions: [Float] = []
    /// Vertex indices, three per triangle.
    var triangleIndices: [UInt32] = []
    /// Edge segments, start xyz then end xyz per segment.
    var edgePoints: [Float] = []
    var bounds: [Double]
    var volume: Double
    var area: Double
    var solids: Int
    var faces: Int
    var buildSeconds: Double
    var threads: Int
    var stepPath: String
    /// Solid index per triangle.
    var triangleSolids: [Int]? = nil
    /// Solid index per edge segment.
    var edgeSolids: [Int]? = nil
    var parts: [PartNode]? = nil
    /// Session-only: `parts` are the saved Project's rather than its program's.
    var hasSavedParts = false
    /// The display mesh's linear deflection in millimeters, where the design
    /// takes a coarser one than its size alone would give.
    var displayDeflection: Double? = nil
    /// Private session artifact used to export STEP without replaying a program.
    /// Never stored in a project archive.
    var brepPath: String? = nil
    var runtime: CADRuntime? = nil

    /// Session-only exact topology and render-element ownership for CAD picking.
    var topology: CADTopology? = nil
    /// Indices into topology.faces, one per preview triangle.
    var triangleFaces: [Int]? = nil
    /// Indices into topology.edges, one per sampled edge segment.
    var edgeFeatures: [Int]? = nil

    /// Exact oriented surface normals, xyz per vertex. Derived worker output
    /// only; project archives never retain display buffers. Synthetic previews
    /// may omit these when no native CAD surface is available.
    var vertexNormals: [Float]? = nil

    /// Successful worker validation receipt, bound to complete replay inputs.
    var validatedHash: String? = nil
    /// The receipt a build that deferred its exact checks and STEP
    /// verification earns once `EngineService.verified` passes.
    var pendingValidationHash: String? = nil

    /// Reconstructed from the complete CAD program; never a replacement for it.
    var assemblyMotion: AssemblyMotion? = nil
    /// Derived rigid placements relative to the built native geometry.
    var assemblyPose: AssemblyPose? = nil

    /// The program reads `lad.print`, so its 3D printing version is a
    /// separate build. Otherwise this geometry also serves for printing.
    var printVersion: Bool? = nil
    /// Program-pinned outward directions that face the build plate, by solid.
    var printDown: [PrintDownPin]? = nil

    /// Keeps private native files alive across copies and history navigation.
    /// Decoding derived worker JSON never grants ownership of arbitrary paths.
    var buildArtifacts: EngineBuildArtifacts? = nil

    /// Session-only viewport buffers, converted once and shared by every copy.
    var preparedDisplay = CADViewportPreparedMesh.Shared()

    private enum CodingKeys: String, CodingKey {
        case bounds, volume, area, solids, faces, buildSeconds, threads, stepPath
        case parts, displayDeflection, brepPath, runtime, topology, validatedHash, pendingValidationHash
        case assemblyMotion, printVersion, printDown
    }

    var vertexCount: Int { positions.count / 3 }
    var triangleCount: Int { triangleIndices.count / 3 }
    var edgeSegmentCount: Int { edgePoints.count / 6 }

    func position(_ index: Int) -> SIMD3<Float> {
        let start = index * 3
        return SIMD3(positions[start], positions[start + 1], positions[start + 2])
    }

    var hasValidNormals: Bool {
        guard let vertexNormals, vertexNormals.count == positions.count else { return false }
        for start in stride(from: 0, to: vertexNormals.count, by: 3) {
            let x = vertexNormals[start], y = vertexNormals[start + 1], z = vertexNormals[start + 2]
            guard x.isFinite, y.isFinite, z.isFinite, abs(x * x + y * y + z * z - 1) <= 0.0001 else { return false }
        }
        return true
    }

    var size: [Double] {
        guard bounds.count == 6 else { return [0, 0, 0] }
        return (0..<3).map { bounds[$0 + 3] - bounds[$0] }
    }
}

struct ChatMessage: Codable, Sendable, Identifiable, Equatable {
    var id = UUID()
    var role: String
    var content: String
    var date = Date()
    var attachments: [SourceAttachment]? = nil
    /// Assistant updates, conversational replies, and validated CAD closeouts.
    var phase: String? = nil
    /// What the user saw and selected when submitting this request.
    var requestView: ProjectRequestView? = nil
    /// The version displayed when this request was submitted, which its
    /// view belongs to.
    var originRevisionID: UUID? = nil
    /// What an assistant response can show in the viewport when the user
    /// asks, in the order the agent first staged them: at most
    /// `ProjectDemonstration.maximumPerResponse`, absent when none; never on commentary.
    var demonstrations: [ProjectDemonstration]? = nil
    /// The library documents the agent added during the request, which the
    /// response shows for the user to find in the library. Absent when none.
    var libraryDocumentIDs: [UUID]? = nil
    /// What the agent reads instead of a status message's content, where LAD
    /// words the same event for it. Absent when both read the content.
    var agentContent: String? = nil

    var requestRevisionID: UUID? { originRevisionID ?? requestView?.revisionID }
}

/// A submitted follow-up awaiting its own turn; distinct from sent chat history.
struct ProjectQueuedRequest: Codable, Sendable, Identifiable, Equatable {
    var id = UUID()
    var content: String
    var date = Date()
    var attachments: [SourceAttachment]? = nil
    /// Capture the choice at enqueue time without changing later composer choices.
    var codexSettings: CodexProjectSettings? = nil
    /// The path of the attachment holding each file the text names, by the
    /// reference as written. The file may disappear, an alias may be retargeted
    /// and another account's home folder differs before the request is sent.
    var capturedSources: [String: String]? = nil
    /// Retained while queued, edited or sent as same-turn information.
    var requestView: ProjectRequestView? = nil
    /// The version displayed at submission, not the one current at dispatch.
    var originRevisionID: UUID? = nil
}

struct ProjectRevision: Codable, Sendable, Identifiable {
    var id = UUID()
    var model: ModelSpec
    var date = Date()
    var preview: PreviewMesh? = nil
    var partLayout: PartLayout? = nil
    var hiddenSolids: [Int]? = nil
    /// Stable default hierarchy, independent of the regenerable display mesh.
    var parts: [PartNode]? = nil
    /// Versions used to validate the saved modeling instructions.
    var runtime: CADRuntime? = nil
    /// The successful conversation turn that produced this validated model.
    var userMessageID: UUID? = nil
    var responseMessageID: UUID? = nil
    /// User-selected colors and opacities, addressed by stable individual part IDs.
    var partColors: [String: PartColor]? = nil
    /// Complete material definitions, addressed by stable individual part IDs.
    /// Absent parts are unassigned.
    var partMaterials: [String: PartMaterial]? = nil
    /// Optional user label; unnamed revisions display their stable history position.
    var name: String? = nil
    /// Reuse expensive validation only while the exact replay inputs match.
    var validatedHash: String? = nil
    /// Joint coordinates are presentation state; the program defines the mates.
    var jointPositions: [String: Double]? = nil
}

/// Revision labels are document metadata, not filenames or generated model titles.
enum ProjectRevisionNaming {
    static let maximumNameBytes = 512

    /// The name a version shows: the user's, or its place in the history.
    static func displayName(_ name: String?, position: Int) -> String { name ?? "v\(position + 1)" }

    static func userName(_ entered: String) throws -> String? {
        guard !NameText.holdsRefusedCharacters(entered) else { throw LADError.message("Version names cannot contain line breaks or control characters.") }
        let name = entered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= maximumNameBytes else {
            throw LADError.message("The version name is too long.")
        }
        return NameText.isBlank(name) ? nil : name
    }

    static func validateSavedName(_ name: String) throws {
        guard try userName(name) == name else {
            throw LADError.message("The saved version name is empty or contains surrounding whitespace.")
        }
    }
}

struct LADProject: Codable, Sendable {
    var formatVersion = 1
    var messages: [ChatMessage]
    var revisions: [ProjectRevision]
    var selectedRevisionID: UUID?
    /// Stable identity for autosave naming, independent of title and revisions.
    /// Identity remains stable across renames and model revisions.
    var projectID: UUID? = nil
    /// Model and reasoning choices travel with this document, not app settings.
    var codexSettings: CodexProjectSettings? = nil
    /// An explicit user name overrides generated design titles for this project.
    var projectName: String? = nil
    /// Grid visibility belongs to the project; absent values use the default.
    var showGrid: Bool? = nil
    /// The 3D printing views are local to this design; absent means off.
    var printVersionView: Bool? = nil
    var printLayoutView: Bool? = nil
    /// Projection and surface rendering choices are local to this design.
    var projectionMode: ViewportProjectionMode? = nil
    var displayMode: ViewportDisplayMode? = nil
    /// Most recently chosen part colors, newest first, local to this design.
    var recentPartColors: [PartColor]? = nil
    /// Materials defined for this design rather than LAD's material library.
    var projectMaterials: [PartMaterial]? = nil
    /// Long-term documents kept with this design; absent when it has none.
    var library: [ProjectLibraryItem]? = nil
    /// The library folders left open in the library pane, in library order.
    var libraryExpandedFolderIDs: [UUID]? = nil
    /// Whether Save New copies the library to the new design; absent means it doesn't.
    var saveNewCopiesLibrary: Bool? = nil
    /// Tool and command activity belongs to this project and survives reopening.
    var taskAudits: [ProjectTaskAudit]? = nil
    /// Pending turns and the current unsent composer travel with this project.
    var queuedRequests: [ProjectQueuedRequest]? = nil
    var draftPrompt: String? = nil
    var draftAttachments: [SourceAttachment]? = nil
    var queuePaused: Bool? = nil
    /// Preferred share of the sidebar height reserved for Parts, local to this project.
    var partsPaneFraction: Double = 0.75
    /// Session-only file baseline for conflict detection, including first save.
    var fileOrigin: ProjectFileOrigin? = nil
    /// Optional Finder presentation image. Package storage saves it separately;
    /// it is never part of conversation, task activity, or CAD replay inputs.
    var thumbnailData: Data? = nil

    private enum CodingKeys: String, CodingKey {
        case formatVersion, messages, revisions, selectedRevisionID, projectID, codexSettings, projectName
        case showGrid, printVersionView, printLayoutView, projectionMode, displayMode, recentPartColors, projectMaterials, library, libraryExpandedFolderIDs
        case saveNewCopiesLibrary, taskAudits, queuedRequests
        case draftPrompt, draftAttachments, queuePaused, partsPaneFraction
    }
}

enum LADError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

enum ResourcePaths {
    static var root: URL {
        if let path = ProcessInfo.processInfo.environment["LAD_ROOT"] { return URL(fileURLWithPath: path) }
        // Packaged app keeps its engine alongside the resource bundle.
        let packaged = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources")
        if Bundle.main.bundleURL.pathExtension == "app" { return packaged }
        if FileManager.default.fileExists(atPath: packaged.appendingPathComponent("Engine/worker.py").path) { return packaged }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}
