import CoreFoundation
import CryptoKit
import Foundation

/// Immutable reconstruction snapshots and branch cursors for one agent task.
/// Commits here never change the design window; final CAD uses the usual path.
@MainActor
final class CADMeshSession {
    struct Output {
        var values: [String: Any]
        var program: String?
        var preview: PreviewMesh?
    }
    /// Records repeat the same few keys for every triangle, so they are kept packed.
    private struct Packed: Sendable {
        let data: Data
        let size: Int
        // Without a pool each unpacked copy stays in memory until the calling task ends.
        init(_ json: Data) throws { data = try autoreleasepool { try (json as NSData).compressed(using: .lzfse) as Data }; size = json.count }
        func json() throws -> Data { try autoreleasepool { try (data as NSData).decompressed(using: .lzfse) as Data } }
    }
    private enum Kind {
        case revision, preview, evidence, fit, comparison

        func released(_ id: String) -> String {
            let (name, again) = switch self {
            case .revision, .preview: ("preview", "Stage its edit again with lad_mesh_try_edit and use the new previewID.")
            case .evidence: ("evidence", "Inspect again with the same query and revision. That gives the same evidenceID, and it works everywhere again.")
            case .fit: ("fit", "Fit the same evidence again with the same options. That gives the same fit ID, and it works everywhere again.")
            case .comparison: ("comparison", "Compare again with lad_mesh_compare and use the new comparisonID.")
            }
            return "LAD released the \(name) \(id) to make room for newer records of this task. \(again)"
        }
    }
    private struct Record {
        var kind: Kind
        var contextID: String
        var content: Packed
        /// The native geometry the record describes.
        var geometry: String?
    }
    private struct Branch { var contextID: String; var history: [String]; var index: Int }
    private struct IntermediateDelivery {
        var contextID: String
        var reason: String
        var unresolved: [String]

        var disclosure: String {
            // What follows a reason over several lines would become part of its last one.
            "Intermediate reconstruction. Stopped because: \(reason)" + (reason.contains("\n") ? "\n\n" : " ")
                + "Unresolved: \(unresolved.joined(separator: "; ")). Full reconstruction acceptance has not passed."
        }
    }
    private let workspace: CADAgentWorkspace
    private var contexts: [String: Data] = [:]
    /// Binary reference geometry per context, in the task workspace. Calls
    /// stage it as a clone; the context JSON holds only its metadata. Contexts
    /// of the same source share one file.
    private var referenceFiles: [String: String] = [:]
    private var contextSourceHashes: [String: String] = [:]
    /// The stored preview comparison of each unchanged revision, reused as
    /// the base report of later edits from that revision.
    private var baseComparisons: [String: String] = [:]
    private var records: [String: Record] = [:]
    /// Records that made room for others. Naming one says how to get it again.
    private var released: [String: (kind: Kind, contextID: String)] = [:]
    /// The evidence and fits that committed revisions were built from.
    private var cited = Set<String>()
    /// What each running call works on: records and the files it writes.
    private var working: [UUID: Set<String>] = [:]
    private var branches: [String: Branch] = [:]
    private var currentBranches: [String: String] = [:]
    private var native: [String: Data] = [:]
    private var display: [String: PreviewMesh] = [:]
    private var displayOrder: [String] = []
    /// Packed records in memory, native geometry in memory, and the files that
    /// hold references and the readable copy of each result.
    private(set) var recordQuota, nativeQuota, fileQuota: CADMeshQuota
    private var hasAuthoredBodies = false
    private var intermediateDeliveries: [String: IntermediateDelivery] = [:]
    private var acceptedRevisions = Set<String>()
    private var acceptedComparisons = Set<String>()
    nonisolated static let maximumBytes = 256 * 1024 * 1024
    /// The part of a limit that meshes and revisions, which are never released,
    /// leave free, so that a final comparison and an export always fit.
    private static let finishingShare = 8

    init(workspace: CADAgentWorkspace, recordLimit: Int = maximumBytes, nativeLimit: Int = maximumBytes, fileLimit: Int = maximumBytes) {
        self.workspace = workspace
        recordQuota = CADMeshQuota(limit: recordLimit)
        nativeQuota = CADMeshQuota(limit: nativeLimit)
        fileQuota = CADMeshQuota(limit: fileLimit)
    }

    func program(contextID: String, revisionID: String) throws -> String? {
        try definition(revisionID, .revision, context: contextID)["script"] as? String
    }

    /// A normal CAD build proves body validity, not agreement with a mesh. Once
    /// reconstruction produces a body, final delivery requires an exact accepted
    /// committed recipe or an explicit intermediate choice for that recipe.
    /// Evidence-only use remains neutral.
    func validateFinalDelivery(program: String) throws -> String? {
        guard hasAuthoredBodies else { return nil }
        var intermediate: IntermediateDelivery?
        for (id, record) in records where record.kind == .revision {
            let revision = try object(record.content.json())
            guard revision["script"] as? String == program else { continue }
            if acceptedRevisions.contains(id) { return nil }
            if let choice = intermediateDeliveries[id], choice.contextID == record.contextID { intermediate = choice }
        }
        if let intermediate { return intermediate.disclosure }
        throw AgentDeliveryRefusal(instructions: "This reconstruction has no passing full final comparison for its exact committed CAD program. Commit the completed revision and run lad_mesh_compare with scope=all and quality=final. Resolve failed or inconclusive checks, or explicitly keep that exact committed revision with lad_mesh_set_delivery(mode=intermediate), providing why work stopped and what remains unresolved. Then deliver that revision by the artifactID its lad_mesh tool returned.",
                                   message: "The reconstruction has not passed the full final comparison with its mesh.")
    }

    private func acceptsFinal(_ report: [String: Any], revisionID: String,
                              revision: [String: Any], contextID: String, sourceHash: String) -> Bool {
        guard let geometryHash = revision["geometry_hash"] as? String,
              let nativeDigest = report["native_geometry_digest"] as? String, !nativeDigest.isEmpty,
              revision["context_ref"] as? String == contextID,
              revision["source_hash"] as? String == sourceHash,
              report["context_revision"] as? String == contextID,
              report["source_hash"] as? String == sourceHash,
              report["model_ref"] as? String == revisionID,
              report["geometry_hash"] as? String == geometryHash,
              report["quality_requested"] as? String == "final",
              report["scope_requested"] as? String == "all",
              report["acceptance"] as? String == "pass",
              report["units"] as? String == "mm",
              (report["scope_completed"] as? [String: Any])?["whole_continuous_cover"] as? Bool == true,
              let dependencies = report["dependencies"] as? [String: Any],
              dependencies["context_revision"] as? String == contextID,
              dependencies["source_hash"] as? String == sourceHash,
              dependencies["geometry_hash"] as? String == geometryHash,
              dependencies["native_geometry_digest"] as? String == nativeDigest else { return false }
        return native[geometryHash] != nil
    }

    func handle(name: String, arguments: [String: Any], engine: EngineService,
                python: String, threads: Int, solidColors: [Int: PartColor] = [:],
                names: STEPItem? = nil) async throws -> Output {
        if ["lad_mesh_commit", "lad_mesh_undo", "lad_mesh_redo", "lad_mesh_branch", "lad_mesh_set_delivery"].contains(name) {
            return try transaction(name, arguments)
        }
        let call = UUID()
        working[call] = []
        defer { working[call] = nil }
        var assets: [String: Data] = [:]
        var clones: [String: URL] = [:]
        var request: [String: Any] = ["operation": String(name.dropFirst(4))]
        var options: [String: Any] = [:]
        let contextID: String?
        let targetID: String?
        if name == "lad_mesh_open_reference" {
            try allowed(arguments, ["path", "units", "maxDeviation", "sourceKind", "policyPath"])
            let path = try text("path", arguments)
            let suffix = try workspace.url(path).pathExtension.lowercased()
            guard ["stl", "json"].contains(suffix) else { throw LADError.message("Open an STL or indexed triangle JSON reference.") }
            guard let number = arguments["maxDeviation"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite, number.doubleValue >= 0 else {
                throw LADError.message("Declare a finite nonnegative maximum deviation in the source units.")
            }
            // The worker reads the source; staging it never loads it here.
            _ = try workspace.fileSize(path, maximumBytes: ProjectStore.maximumSTEPBytes)
            clones["source." + suffix] = try workspace.url(path)
            request["sourceAsset"] = "source." + suffix
            options = ["units": try text("units", arguments), "max_deviation": number.doubleValue,
                       "source_kind": arguments["sourceKind"] ?? "unknown"]
            try stageJSON("policyPath", arguments, as: "policy.json", key: "policyAsset", assets: &assets, request: &request)
            contextID = nil; targetID = nil
        } else {
            let context = try text("contextID", arguments)
            guard let data = contexts[context], let reference = referenceFiles[context] else {
                throw LADError.message("This reference context is unavailable in the current task.")
            }
            contextID = context; assets["context.json"] = data; request["contextAsset"] = "context.json"
            clones["reference.npz"] = try workspace.url(reference); request["referenceAsset"] = "reference.npz"
            let id = try text(name == "lad_mesh_compare" ? "targetID" : "revisionID", arguments)
            let target = try record(id, name == "lad_mesh_compare" ? [.revision, .preview] : [.revision], context: context, for: call)
            targetID = id; assets["revision.json"] = try target.content.json(); request["revisionAsset"] = "revision.json"
            if let hash = target.geometry {
                guard let bytes = native[hash] else { throw LADError.message("This reconstruction's exact geometry is unavailable.") }
                assets["source.brep"] = bytes; request["brepAsset"] = "source.brep"
            }
            switch name {
            case "lad_mesh_inspect":
                try allowed(arguments, ["contextID", "revisionID", "queryPath"])
                try stageJSON("queryPath", arguments, as: "query.json", key: "queryAsset", required: true, assets: &assets, request: &request)
                let query = try object(assets["query.json"]!)
                let records = try referencedRecords(query, .evidence, context: context, for: call)
                assets["evidence.json"] = try await encodedRecords(records); request["evidenceAsset"] = "evidence.json"
            case "lad_mesh_fit":
                try allowed(arguments, ["contextID", "revisionID", "evidenceIDs", "families", "constraintsPath"])
                let ids = try strings("evidenceIDs", arguments)
                guard !ids.isEmpty else { throw LADError.message("Select evidence from lad_mesh_inspect before fitting.") }
                let records = try ids.map { try record($0, [.evidence], context: context, for: call) }
                assets["evidence.json"] = try await encodedRecords(records); request["evidenceAsset"] = "evidence.json"
                options["families"] = arguments["families"] ?? "auto"
                try stageJSON("constraintsPath", arguments, as: "constraints.json", key: "constraintsAsset", assets: &assets, request: &request, array: true)
            case "lad_mesh_try_edit":
                try allowed(arguments, ["contextID", "revisionID", "editPath", "programPath"])
                try stageJSON("editPath", arguments, as: "edit.json", key: "editAsset", required: true, assets: &assets, request: &request)
                var edit = try object(assets["edit.json"]!)
                guard !containsInlineSource(edit) else { throw LADError.message("Supply CAD source through programPath, never inline in the edit record or an atomic child edit.") }
                if let programPath = arguments["programPath"] ?? edit.removeValue(forKey: "programPath") {
                    guard let path = programPath as? String else { throw LADError.message("Use a CAD program file path.") }
                    assets["program.py"] = try workspace.read(path, maximumBytes: 200_000)
                    request["programAsset"] = "program.py"
                }
                assets["edit.json"] = try json(edit)
                let records = try referencedRecords(edit, .fit, context: context, for: call)
                assets["fits.json"] = try await encodedRecords(records); request["fitsAsset"] = "fits.json"
                if let base = baseComparisons[id], self.records[base] != nil {
                    assets["base-comparison.json"] = try record(base, [.comparison], context: context, for: call).content.json(); request["baseComparisonAsset"] = "base-comparison.json"
                }
            case "lad_mesh_compare":
                try allowed(arguments, ["contextID", "targetID", "scope", "quality"])
                options = ["scope": arguments["scope"] ?? "all", "quality": arguments["quality"] ?? "preview"]
                let records = try referencedRecords(arguments["scope"] ?? "all", .evidence, context: context, for: call)
                assets["evidence.json"] = try await encodedRecords(records); request["evidenceAsset"] = "evidence.json"
            case "lad_mesh_export_step":
                try allowed(arguments, ["contextID", "revisionID", "comparisonID", "path"])
                let reportData = try record(try text("comparisonID", arguments), [.comparison], context: context, for: call).content.json()
                let report = try await decoded(reportData)
                guard report["model_ref"] as? String == id else { throw LADError.message("The acceptance report belongs to another reconstruction revision.") }
                assets["comparison.json"] = reportData; request["comparisonAsset"] = "comparison.json"
                let colors: [[String: Any]] = solidColors.keys.sorted().map { index in
                    let color = solidColors[index]!
                    var value: [String: Any] = ["red": color.red, "green": color.green, "blue": color.blue]
                    if color.alpha != 1 { value["alpha"] = color.alpha }
                    return ["solidIndex": index, "color": value]
                }
                assets["colors.json"] = try json(colors); request["colorsAsset"] = "colors.json"
                if let names { assets["names.json"] = try JSONEncoder().encode(names); request["namesAsset"] = "names.json" }
            default: throw LADError.message("The reconstruction command is unavailable.")
            }
        }
        request["options"] = options
        // The process starts after this and gets all of its time, so it can
        // leave what it has found before the engine would end it.
        request["deadline"] = (engine.awakeTime() + engine.resourceLimits.processTime) / .seconds(1)
        let output = try await engine.meshOperation(request: json(request), files: assets, clones: clones, python: python, threads: threads)
        try Task.checkCancellation()
        let metadata = output.metadata, workerRecordData = output.record, nativeData = output.native
        let preparation = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let values = try JSONSerialization.jsonObject(with: metadata) as? [String: Any],
                  let value = try JSONSerialization.jsonObject(with: workerRecordData) as? [String: Any],
                  // A number out of range reads as infinity, which writing it again would trap on.
                  JSONSerialization.isValidJSONObject(values), JSONSerialization.isValidJSONObject(value) else {
                throw LADError.message("The reconstruction returned an invalid record.")
            }
            try Task.checkCancellation()
            let recordHash = SHA256.hexDigest(workerRecordData)
            let nativeHash = nativeData.map { SHA256.hexDigest($0) }
            try Task.checkCancellation()
            return (values, value, recordHash, nativeHash)
        }
        let (metadataValues, full, recordHash, nativeHash) = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: { preparation.cancel() }
        try Task.checkCancellation()
        var values = metadataValues
        for key in ["native_preview", "program_available", "step_available"] { values.removeValue(forKey: key) }
        guard full["status"] as? String != "error" else { return Output(values: values, program: nil, preview: nil) }
        let recordURL = try await writeRecord(output.record, hash: recordHash, for: call)
        values["recordPath"] = recordURL.path
        var program: String?
        var returnedPreview: PreviewMesh?
        if name == "lad_mesh_open_reference" {
            let payload = try dictionary(full["payload"])
            let context = try dictionary(payload["context"]), revision = try dictionary(payload["revision"])
            let identity = try text("id", context), revisionID = try text("id", revision)
            let sourceHash = try text("source_hash", context)
            let sourceUnits = try text("source_units", context)
            let contextBytes = try json(context)
            let revisionContent = try await packed(revision)
            guard let published = output.reference else { throw LADError.message("The reconstruction reference geometry is missing.") }
            if contexts[identity] == nil {
                let reference = try retainReference(published, source: sourceHash + sourceUnits)
                try reserveRecord(identity, bytes: contextBytes.count, leaving: recordQuota.limit / Self.finishingShare)
                contexts[identity] = contextBytes; referenceFiles[identity] = reference
            }
            contextSourceHashes[identity] = sourceHash
            try retain(revisionID, Record(kind: .revision, contextID: identity, content: revisionContent), for: call)
            let branch = "branch-" + UUID().uuidString
            branches[branch] = Branch(contextID: identity, history: [revisionID], index: 0)
            currentBranches[identity] = branch
            values.merge(["contextID": identity, "revisionID": revisionID, "branchID": branch, "units": "mm"]) { _, new in new }
        } else if let contextID {
            values["contextID"] = contextID
            switch name {
            case "lad_mesh_inspect":
                if let payload = full["payload"] as? [String: Any] {
                    let id = try identity(payload, keys: ["id", "evidence_id"])
                    try retain(id, Record(kind: .evidence, contextID: contextID, content: try await packed(payload)), for: call)
                    values["evidenceID"] = id
                }
            case "lad_mesh_fit":
                var prepared: [(String, Packed)] = []
                for candidate in full["payload"] as? [[String: Any]] ?? [] {
                    prepared.append((try text("id", candidate), try await packed(candidate)))
                }
                for (id, content) in prepared { try retain(id, Record(kind: .fit, contextID: contextID, content: content), for: call) }
            case "lad_mesh_try_edit":
                if var payload = full["payload"] as? [String: Any] {
                    let id = try text("id", payload)
                    // A newly computed base report is kept once, as the
                    // revision's comparison, rather than in every edit preview.
                    if let base = payload.removeValue(forKey: "base_comparison") as? [String: Any],
                       let baseID = base["comparison_id"] as? String, let targetID {
                        try retain(baseID, Record(kind: .comparison, contextID: contextID, content: try await packed(base)), for: call)
                        baseComparisons[targetID] = baseID
                    }
                    let content = try await packed(payload), geometry = payload["geometry_hash"] as? String
                    if let bytes = output.native, let geometry {
                        guard nativeHash == geometry else { throw LADError.message("The reconstruction native geometry identity is invalid.") }
                        try retainNative(bytes, hash: geometry)
                    }
                    try retain(id, Record(kind: .preview, contextID: contextID, content: content, geometry: geometry), for: call)
                    returnedPreview = output.preview ?? targetID.flatMap { display[$0] }
                    if let returnedPreview { cacheDisplay(returnedPreview, id: id) }
                    // Native validity and final eligibility are separate. A
                    // body rejected by an invariant or representation gate
                    // must not escape final source checks through lad_build.
                    if let script = payload["script"] as? String, !script.isEmpty,
                       !(payload["body_ids"] as? [String] ?? []).isEmpty,
                       let hash = payload["geometry_hash"] as? String, native[hash] != nil {
                        hasAuthoredBodies = true
                    }
                    if payload["commit_eligible"] as? Bool == true, let script = payload["script"] as? String {
                        program = script
                        values["programPath"] = try workspace.write(Data(script.utf8), path: "mesh/programs/\(id).py").path
                    }
                    values["previewID"] = id
                }
            case "lad_mesh_compare":
                if var payload = full["payload"] as? [String: Any] {
                    let id = (payload["comparison_id"] as? String) ?? (payload["id"] as? String) ?? "comparison-\(UUID().uuidString)"
                    payload["comparison_id"] = id
                    let content = try await packed(payload)
                    var acceptedRevision: String?
                    let revision = targetID.flatMap { records[$0] }.flatMap { $0.kind == .revision ? $0 : nil }
                    if let targetID, let revision, let sourceHash = contextSourceHashes[contextID] {
                        let definition = try await decoded(revision.content.json())
                        if acceptsFinal(payload, revisionID: targetID, revision: definition, contextID: contextID, sourceHash: sourceHash) {
                            acceptedRevision = targetID
                        }
                    }
                    try retain(id, Record(kind: .comparison, contextID: contextID, content: content), for: call)
                    if let acceptedRevision { acceptedRevisions.insert(acceptedRevision); acceptedComparisons.insert(id) }
                    if let targetID, revision != nil, payload["quality_requested"] as? String == "preview",
                       payload["scope_requested"] as? String == "all" { baseComparisons[targetID] = id }
                    values["comparisonID"] = id
                }
            case "lad_mesh_export_step":
                if let bytes = output.step {
                    let path = arguments["path"] as? String ?? "mesh/exports/\(UUID().uuidString).step"
                    values["path"] = try await writeOutput(bytes, path: path).path
                }
            default: break
            }
        }
        return Output(values: values, program: program, preview: returnedPreview)
    }

    private func transaction(_ name: String, _ arguments: [String: Any]) throws -> Output {
        let context = try text("contextID", arguments)
        guard contexts[context] != nil, let branchID = currentBranches[context], var branch = branches[branchID] else {
            throw LADError.message("This reconstruction branch is unavailable in the current task.")
        }
        var payload: [String: Any]
        var preparedProgramPath: String?
        switch name {
        case "lad_mesh_set_delivery":
            try allowed(arguments, ["contextID", "revisionID", "mode", "reason", "unresolved"])
            let id = try text("revisionID", arguments)
            let revision = try definition(id, .revision, context: context)
            guard let script = revision["script"] as? String, !script.isEmpty,
                  revision["geometry_hash"] is String,
                  !(revision["body_ids"] as? [String] ?? []).isEmpty else {
                throw LADError.message("Choose a committed reconstruction containing valid solid bodies for delivery.")
            }
            let mode = try text("mode", arguments)
            let choice: IntermediateDelivery?
            switch mode {
            case "intermediate":
                guard let given = arguments["reason"], let unresolved = arguments["unresolved"] as? [String], (1...8).contains(unresolved.count) else {
                    throw LADError.message("Keeping an intermediate reconstruction requires a reason of at most 512 characters and 1–8 nonempty unresolved items of at most 256 characters each.")
                }
                let reason = try AgentToolText.lines(given, named: "reason", maximum: 512)
                for (index, item) in unresolved.enumerated() {
                    try AgentToolText.check(item, named: "unresolved[\(index)]", refusing: ["\0"])
                    try AgentToolText.limit(item, named: "unresolved[\(index)]", length: item.unicodeScalars.count, to: 256)
                }
                let intermediate = IntermediateDelivery(contextID: context, reason: reason, unresolved: unresolved)
                choice = intermediate
                payload = ["revisionID": id, "delivery": mode, "reason": reason, "unresolved": unresolved,
                           "disclosure": intermediate.disclosure, "scope": "this exact committed reconstruction recipe only"]
            case "verified":
                guard arguments["reason"] == nil, arguments["unresolved"] == nil else {
                    throw LADError.message("Use reason and unresolved only when explicitly keeping an intermediate reconstruction.")
                }
                choice = nil
                payload = ["revisionID": id, "delivery": mode, "scope": "final delivery requires this exact revision's passing full final comparison"]
            default:
                throw LADError.message("Choose verified or intermediate reconstruction delivery.")
            }
            preparedProgramPath = try workspace.write(Data(script.utf8), path: "mesh/programs/\(id).py").path
            intermediateDeliveries[id] = choice
        case "lad_mesh_commit":
            try allowed(arguments, ["contextID", "previewID", "expectedRevisionID"])
            let expected = try text("expectedRevisionID", arguments)
            let previewID = try text("previewID", arguments)
            let preview = try definition(previewID, .preview, context: context)
            guard branch.history[branch.index] == expected, preview["base_revision"] as? String == expected else {
                throw LADError.message("The preview is stale for this branch. Preview an edit against its current revision.")
            }
            guard preview["commit_eligible"] as? Bool == true else { throw LADError.message("The preview did not pass the intermediate commit gates.") }
            var revision = preview
            for key in ["quick_comparison", "base_revision", "commit_eligible", "state"] { revision.removeValue(forKey: key) }
            revision["parent_revision"] = expected
            let id = "revision-" + SHA256.hexDigest(try json(revision))
            revision["id"] = id
            if let script = revision["script"] as? String {
                preparedProgramPath = try workspace.write(Data(script.utf8), path: "mesh/programs/\(id).py").path
            }
            try retain(id, Record(kind: .revision, contextID: context, content: Packed(json(revision)), geometry: revision["geometry_hash"] as? String),
                       leaving: recordQuota.limit / Self.finishingShare)
            cited.formUnion(names(in: revision).filter { [.evidence, .fit].contains(records[$0]?.kind ?? released[$0]?.kind) })
            branch.history = Array(branch.history.prefix(branch.index + 1)) + [id]; branch.index += 1
            branches[branchID] = branch
            if let preview = display[previewID] { cacheDisplay(preview, id: id) }
            payload = ["revisionID": id, "branchID": branchID, "committed": true,
                       "scope": "private reconstruction branch; design window unchanged"]
        case "lad_mesh_undo", "lad_mesh_redo":
            try allowed(arguments, ["contextID", "expectedRevisionID"])
            if let expected = arguments["expectedRevisionID"] as? String, expected != branch.history[branch.index] {
                throw LADError.message("The reconstruction branch changed before this history request.")
            }
            let next = branch.index + (name == "lad_mesh_undo" ? -1 : 1)
            guard branch.history.indices.contains(next) else { throw LADError.message("No reconstruction revision is available in that history direction.") }
            let nextRecord = try definition(branch.history[next], .revision, context: context)
            if let script = nextRecord["script"] as? String {
                preparedProgramPath = try workspace.write(Data(script.utf8), path: "mesh/programs/\(branch.history[next]).py").path
            }
            branch.index = next; branches[branchID] = branch
            payload = ["revisionID": branch.history[next], "branchID": branchID]
        case "lad_mesh_branch":
            try allowed(arguments, ["contextID", "revisionID"])
            let id = try text("revisionID", arguments)
            let nextRecord = try definition(id, .revision, context: context)
            if let script = nextRecord["script"] as? String {
                preparedProgramPath = try workspace.write(Data(script.utf8), path: "mesh/programs/\(id).py").path
            }
            let newBranch = "branch-" + UUID().uuidString
            var ancestry = [id]
            var cursor = nextRecord
            while let parent = cursor["parent_revision"] as? String {
                guard !ancestry.contains(parent) else { throw LADError.message("The reconstruction history contains a dependency cycle.") }
                cursor = try definition(parent, .revision, context: context)
                ancestry.append(parent)
            }
            let history = Array(ancestry.reversed())
            branches[newBranch] = Branch(contextID: context, history: history, index: history.count - 1); currentBranches[context] = newBranch
            payload = ["revisionID": id, "branchID": newBranch]
        default: throw LADError.message("The reconstruction transaction is unavailable.")
        }
        let id = payload["revisionID"] as! String
        let revision = try definition(id, .revision, context: context)
        if let preparedProgramPath { payload["programPath"] = preparedProgramPath }
        var values: [String: Any] = ["status": "ok", "payload": payload, "contextID": context, "revisionID": id,
                                    "diagnostics": [], "provenance": ["context_ref": context, "dependency_revisions": [id]]]
        if let delivery = payload["delivery"] { values["delivery"] = delivery }
        if let disclosure = payload["disclosure"] { values["disclosure"] = disclosure }
        return Output(values: values,
                      program: revision["script"] as? String, preview: display[id])
    }

    private func cacheDisplay(_ preview: PreviewMesh, id: String) {
        display[id] = preview; displayOrder.removeAll { $0 == id }; displayOrder.append(id)
        while displayOrder.count > CADAgentTools.retainedCandidatePreviews { display.removeValue(forKey: displayOrder.removeFirst()) }
    }
    private func containsInlineSource(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return object["program"] != nil || object["script"] != nil || object.values.contains(where: containsInlineSource)
        }
        return (value as? [Any])?.contains(where: containsInlineSource) ?? false
    }
    /// Keep the published geometry of a source in the task workspace.
    private func retainReference(_ published: URL, source: String) throws -> String {
        let path = "mesh/references/\(SHA256.hexDigest(Data(source.utf8))).npz"
        guard !fileQuota.contains(path) else { return path }
        let destination = try workspace.prepareOutput(path)
        try? FileManager.default.removeItem(at: destination)
        guard copyfile(published.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw LADError.message("The reconstruction reference geometry could not be kept.")
        }
        do {
            let size = try workspace.fileSize(path, maximumBytes: ProjectStore.maximumSTEPBytes)
            guard reserveFile(path, bytes: size, leaving: fileQuota.limit / Self.finishingShare) else {
                throw LADError.message("This mesh takes \(Self.megabytes(size)), more than the meshes already open leave for it in this task. Continue with one that is open, or open one with fewer triangles.")
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return path
    }

    private func isWorking(on id: String) -> Bool { working.values.contains { $0.contains(id) } }

    /// Make room for a file and remove those that made it.
    private func reserveFile(_ path: String, bytes: Int, leaving room: Int = 0) -> Bool {
        let references = Set(referenceFiles.values)
        guard let old = fileQuota.add(path, bytes: bytes, leaving: room, need: { path in
            references.contains(path) || isWorking(on: path) ? .required : .none
        }) else { return false }
        for path in old { try? workspace.removeFile(path) }
        return true
    }

    private func reserveRecord(_ id: String, bytes: Int, leaving room: Int = 0) throws {
        guard let old = recordQuota.add(id, bytes: bytes, leaving: room, need: { id in
            if contexts[id] != nil || records[id]?.kind == .revision || acceptedComparisons.contains(id) || isWorking(on: id) { return .required }
            return cited.contains(id) ? .cited : .none
        }) else {
            throw LADError.message("This record takes \(Self.megabytes(bytes)), more than the committed revisions leave for it in this task. Compare, export or deliver a committed revision, or ask for less in one step.")
        }
        old.forEach(release)
    }

    private func retain(_ id: String, _ record: Record, for call: UUID? = nil, leaving room: Int = 0) throws {
        try reserveRecord(id, bytes: record.content.data.count, leaving: room)
        if records[id] == nil { records[id] = record; released[id] = nil }
        if let call { working[call]?.insert(id) }
    }

    private func retainNative(_ bytes: Data, hash: String) throws {
        let required = Set(records.compactMap { $1.kind == .revision || isWorking(on: $0) ? $1.geometry : nil })
        guard let old = nativeQuota.add(hash, bytes: bytes.count, need: { required.contains($0) ? .required : .none }) else {
            throw LADError.message("This body's geometry takes \(Self.megabytes(bytes.count)), more than the committed revisions leave for it in this task. Compare, export or deliver a committed revision, or build a body with fewer faces.")
        }
        native[hash] = bytes
        for hash in old {
            native[hash] = nil
            for id in records.filter({ $0.value.geometry == hash }).keys { recordQuota.remove(id); release(id) }
        }
    }

    private func release(_ id: String) {
        if let record = records.removeValue(forKey: id) { released[id] = (record.kind, record.contextID) }
    }

    private static func megabytes(_ bytes: Int) -> String { "\((bytes + 1_048_575) / 1_048_576) MB" }

    /// A record an agent names. A call keeps those it works on until it ends.
    private func record(_ id: String, _ kinds: [Kind], context: String, for call: UUID? = nil) throws -> Record {
        guard let (kind, contextID) = records[id].map({ ($0.kind, $0.contextID) }) ?? released[id],
              kinds.contains(kind), contextID == context else {
            throw LADError.message(kinds.contains(.revision)
                ? "This exact reconstruction revision is unavailable in the requested context."
                : "A reconstruction handle is stale, unknown or belongs to another context.")
        }
        guard let value = records[id] else { throw LADError.message(kind.released(id)) }
        recordQuota.use(id)
        if let geometry = value.geometry { nativeQuota.use(geometry) }
        if let call { working[call]?.insert(id) }
        return value
    }
    private func definition(_ id: String, _ kind: Kind, context: String) throws -> [String: Any] {
        try object(record(id, [kind], context: context).content.json())
    }
    private func names(in value: Any) -> Set<String> {
        if let name = value as? String { return [name] }
        if let values = value as? [Any] { return values.reduce(into: []) { $0.formUnion(names(in: $1)) } }
        return ((value as? [String: Any])?.values).map { $0.reduce(into: []) { $0.formUnion(names(in: $1)) } } ?? []
    }
    private func referencedRecords(_ object: Any, _ kind: Kind, context: String, for call: UUID) throws -> [Record] {
        try names(in: object).filter { (records[$0]?.kind ?? released[$0]?.kind) == kind }.sorted()
            .map { try record($0, [kind], context: context, for: call) }
    }
    private func stageJSON(_ argument: String, _ arguments: [String: Any], as name: String, key: String,
                           required: Bool = false, assets: inout [String: Data], request: inout [String: Any], array: Bool = false) throws {
        guard let supplied = arguments[argument] else {
            if required { throw LADError.message("Supply a workspace JSON file through \(argument).") }; return
        }
        guard let path = supplied as? String else { throw LADError.message("Use a workspace JSON file path.") }
        let bytes = try workspace.read(path, maximumBytes: 2_000_000)
        let value = try CheckedJSON.read(bytes, named: "JSON file passed as \(argument)")
        guard array ? value is [Any] : value is [String: Any] else { throw LADError.message("The reconstruction JSON file has an invalid root value.") }
        assets[name] = bytes; request[key] = name
    }
    private func writeRecord(_ data: Data, hash: String, for call: UUID) async throws -> URL {
        let path = "mesh/records/\(hash).json"
        // Reserve first: a canceled write may already have published its file.
        guard reserveFile(path, bytes: data.count) else {
            throw LADError.message("This result takes \(Self.megabytes(data.count)), more than the open meshes leave for it in this task. Ask for less in one step, such as a smaller selection or fewer sections.")
        }
        working[call]?.insert(path)
        return try await writeOutput(data, path: path)
    }
    private func writeOutput(_ data: Data, path: String) async throws -> URL {
        let workspace = workspace
        let writing = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try workspace.write(data, path: path)
        }
        let url = try await withTaskCancellationHandler { try await writing.value }
            onCancel: { writing.cancel() }
        try Task.checkCancellation()
        return url
    }
    private func identity(_ values: [String: Any], keys: [String]) throws -> String {
        for key in keys { if let id = values[key] as? String, !id.isEmpty { return id } }
        throw LADError.message("The reconstruction result has no stable identity.")
    }
    private func text(_ key: String, _ values: [String: Any]) throws -> String {
        guard let value = values[key] else { throw LADError.message("Supply a valid reconstruction argument for \(key).") }
        return try AgentToolText.line(value, named: key)
    }
    private func strings(_ key: String, _ values: [String: Any]) throws -> [String] {
        guard let result = values[key] as? [String], (1...32).contains(result.count), Set(result).count == result.count else { throw LADError.message("Supply between 1 and 32 distinct reconstruction evidence handles.") }
        return result
    }
    private func allowed(_ values: [String: Any], _ keys: Set<String>) throws {
        guard Set(values.keys).isSubset(of: keys) else { throw LADError.message("The reconstruction command contains unsupported arguments.") }
    }
    private func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let result = value as? [String: Any] else { throw LADError.message("The reconstruction returned an invalid record.") }; return result
    }
    private func object(_ data: Data) throws -> [String: Any] { try dictionary(JSONSerialization.jsonObject(with: data)) }
    private func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) }
    private func decoded(_ data: Data) async throws -> [String: Any] {
        let decoding = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LADError.message("The reconstruction returned an invalid record.")
            }
            try Task.checkCancellation()
            return value
        }
        let value = try await withTaskCancellationHandler { try await decoding.value }
            onCancel: { decoding.cancel() }
        try Task.checkCancellation()
        return value
    }
    /// The records as one JSON array.
    private func encodedRecords(_ records: [Record]) async throws -> Data {
        let contents = records.map(\.content), size = contents.reduce(0) { $0 + $1.size }
        guard size <= Self.maximumBytes else {
            throw LADError.message("The records this step names take \(Self.megabytes(size)) together, more than the \(Self.megabytes(Self.maximumBytes)) one step may use. Name fewer or smaller ones.")
        }
        let encoding = Task.detached(priority: .userInitiated) {
            var data = Data("[".utf8)
            for content in contents {
                try Task.checkCancellation()
                if data.count > 1 { data.append(UInt8(ascii: ",")) }
                data.append(try content.json())
            }
            data.append(UInt8(ascii: "]"))
            return data
        }
        let data = try await withTaskCancellationHandler { try await encoding.value }
            onCancel: { encoding.cancel() }
        try Task.checkCancellation()
        return data
    }
    private func packed(_ value: Any) async throws -> Packed {
        let encoding = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
            try Task.checkCancellation()
            return try Packed(data)
        }
        let content = try await withTaskCancellationHandler { try await encoding.value }
            onCancel: { encoding.cancel() }
        try Task.checkCancellation()
        return content
    }
}
