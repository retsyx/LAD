import Foundation
import simd

/// What a demonstration step can script. An aspect is scripted when any
/// step sets it. While a demonstration shows, the viewport takes over its
/// scripted aspects and leaves every other aspect to the user. The highlight
/// and dimensions are overlays on whatever the viewport shows; an explode
/// displaces parts for display only, after the pose.
enum ProjectDemonstrationAspect: String, Codable, Sendable, CaseIterable, Comparable {
    case camera, section, pose, explode, visibility, highlight, dimensions

    static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// A scripted orbit camera: target in CAD-world millimetres; yaw, elevation
/// and roll in radians, as in `ProjectRequestViewport`. It does not choose a
/// projection; orthographic views show the same framing at the target.
struct ProjectDemonstrationCamera: Codable, Sendable, Equatable {
    var target: [Double]
    var yaw: Double
    var elevation: Double
    var roll: Double = 0
    var distance: Double

    init(target: [Double], yaw: Double, elevation: Double, roll: Double = 0, distance: Double) {
        self.target = target
        self.yaw = yaw
        self.elevation = elevation
        self.roll = roll
        self.distance = distance
    }

    init(_ rig: CameraRig) {
        self.init(target: [rig.target.x, rig.target.y, rig.target.z], yaw: rig.yaw, elevation: rig.elevation,
                  roll: rig.roll, distance: rig.distance)
    }

    /// `base` showing this camera's view, keeping its orbit center, radius
    /// and projection.
    func rig(on base: CameraRig = CameraRig()) -> CameraRig {
        var rig = base
        if target.count == 3 { rig.target = SIMD3(target[0], target[1], target[2]) }
        rig.yaw = yaw
        rig.elevation = elevation
        rig.roll = roll
        rig.distance = distance
        return rig
    }

    /// How many times as far away a scripted camera stands in a
    /// `width`×`height` view. Scripted cameras are fitted at 4:3, which frames
    /// what each step shows within the height of any view at least as wide as
    /// it is tall; a narrower view moves them back so the same framing fits
    /// its width.
    static func framing(width: Double, height: Double) -> Double {
        let aspect = width / height
        guard aspect.isFinite, aspect > 0, aspect < 1 else { return 1 }
        let tangent = CameraRig().tangent
        return sin(atan(tangent)) / sin(atan(tangent * aspect))
    }

    /// `base` showing this scripted camera's view, framed for a
    /// `width`×`height` view as far out as one goes.
    func rig(on base: CameraRig = CameraRig(), width: Double, height: Double) -> CameraRig {
        var rig = rig(on: base)
        rig.distance *= Self.framing(width: width, height: height)
        rig.keepInRange()
        return rig
    }

    /// The isometric camera fitted to `bounds` at `width`×`height`, which a
    /// scripted camera starts from when the first step leaves it unset.
    /// Resolved for perspective, it frames the same at the target in either
    /// projection.
    static func fittedIsometric(bounds: [Double], width: Double = 1_024, height: Double = 768) -> Self? {
        guard let pose = try? CADAgentCamera().resolved(view: "isometric", bounds: bounds, width: width, height: height,
                                                         orthographic: false) else { return nil }
        return Self(pose.rig)
    }

    var isValid: Bool {
        target.count == 3 && target.allSatisfy { $0.isFinite && abs($0) <= CameraRig.maximumCoordinate } &&
            [yaw, elevation, roll].allSatisfy { $0.isFinite && abs($0) <= 1e6 } &&
            distance.isFinite && distance > 0 && distance <= 1e9
    }
}

/// A step's camera in `lad_render`'s vocabulary: a preset view and its
/// camera arguments. Resolved like `lad_render` resolves them for the parts
/// it shows: the automatic fit, the default target and zoom frame the parts
/// the step shows where the step shows them; an explicit position and target
/// keep their exact meaning.
struct ProjectDemonstrationCameraRequest: Sendable, Equatable {
    var view = "isometric"
    var camera = CADAgentCamera()

    /// The camera framing `bounds` at 4:3 in perspective, which frames the
    /// same at its target in either projection; `ProjectDemonstrationCamera.framing`
    /// fits other viewport shapes.
    func resolved(bounds: [Double]) throws -> ProjectDemonstrationCamera {
        var rig = try camera.resolved(view: view, bounds: bounds, width: 1_024, height: 768, orthographic: false).rig
        // As far out as the viewport can show it.
        rig.keepInRange()
        return ProjectDemonstrationCamera(rig)
    }
}

/// Parts and features the agent points out together, optionally with a
/// callout label. Recorded like a request's selection (see
/// `ProjectRequestView.capture`), so stable part IDs find solids a replay
/// enumerated in another order.
struct ProjectDemonstrationHighlightGroup: Codable, Sendable, Equatable {
    var label: String? = nil
    var parts: [ProjectSelectedPart] = []
    var features: [ProjectSelectedFeature] = []

    static let maximumLabelLength = 24

    /// Whether a text can label a highlight or a dimension.
    static func isLabel(_ text: String) -> Bool {
        !text.isEmpty && text.count <= maximumLabelLength && ProjectDemonstration.isOneLine(text)
    }

    /// Part IDs of the highlighted parts and of the parts owning highlighted features.
    var partIDs: Set<String> { Set(parts.map(\.partID)).union(features.compactMap(\.partID)) }
}

/// A dimension LAD measured between two parts or features: a line between
/// their closest points labelled with the exact minimum distance. LAD measures
/// it with its own measurement code when the agent stages the demonstration;
/// the agent never supplies the number.
struct ProjectDemonstrationDimension: Codable, Sendable, Equatable {
    /// One end: a whole single-solid part or a feature, recorded like a
    /// request's selection, and the closest point on it.
    struct End: Codable, Sendable, Equatable {
        var part: ProjectSelectedPart? = nil
        var feature: ProjectSelectedFeature? = nil
        /// The closest point in its solid's built coordinates, so the line
        /// stays on the part wherever the display places it. Empty until measured.
        var point: [Double] = []

        var partID: String? { part?.partID ?? feature?.partID }
        var solidIndex: Int? { part?.solidIndex ?? feature?.id.solidIndex }
    }

    /// The ends the agent names, before LAD measures them.
    struct Request: Sendable, Equatable {
        var label: String? = nil
        var from: End
        var to: End

        /// Whether the ends lie on different parts, whose distance depends on the pose.
        var spansParts: Bool {
            from.partID.map { $0 != to.partID } ?? (from.solidIndex != to.solidIndex)
        }
    }

    var label: String? = nil
    var from: End
    var to: End
    /// Millimetres, at the pose the step shows.
    var value: Double

    static let maximumPerStep = 8

    /// What the dimension reads, its label first.
    var text: String {
        let value = CADMeasurementMetric(id: "dimension", label: "", values: [value], unit: .length).displayValue
        return label.map { "\($0) \(value)" } ?? value
    }
}

/// Parts an exploded view moves apart by one displacement, for display only.
struct ProjectDemonstrationExplode: Sendable, Equatable {
    /// Part or folder IDs.
    var parts: [String]
    /// CAD-world millimetres.
    var offset: [Double]
}

/// A step as the agent stages it. Every aspect is optional; a value carries
/// forward to later steps until another step sets it. Section planes are
/// already in the version's terms and highlight targets recorded with their
/// part IDs; the camera is resolved for what the step shows.
struct ProjectDemonstrationStepSpec: Sendable, Equatable {
    enum Section: Sendable, Equatable {
        case off
        case plane(ProjectRequestSection)
    }

    var camera: ProjectDemonstrationCameraRequest? = nil
    var section: Section? = nil
    /// Requested positions by joint; joints the step leaves out keep the
    /// previous step's positions. The resolver solves the complete pose.
    var jointPositions: [String: Double]? = nil
    var drivingJoint: String? = nil
    /// Part or folder IDs. A step sets either `hide` or `showOnly`.
    var hide: [String]? = nil
    var showOnly: [String]? = nil
    /// Parts drawn temporarily translucent.
    var ghost: [String]? = nil
    /// Display displacements; a later group wins for a part in two.
    var explode: [ProjectDemonstrationExplode]? = nil
    var highlight: [ProjectDemonstrationHighlightGroup]? = nil
    /// Dimensions to measure at the step's pose; see `ProjectDemonstration.dimensionRequests`.
    var dimensions: [ProjectDemonstrationDimension.Request]? = nil
    var caption: String? = nil
    /// Seconds to move from the previous step; 0 cuts.
    var transition: Double? = nil
    /// Seconds to stay once arrived.
    var hold: Double? = nil

    var setsVisibility: Bool { hide != nil || showOnly != nil || ghost != nil }
    /// Whether the step moves something the transition can ease.
    var setsMotion: Bool { camera != nil || section != nil || jointPositions != nil || explode != nil }
}

/// One resolved step, as saved. Each scripted aspect has its complete value
/// in every step; unscripted aspects are nil.
struct ProjectDemonstrationStep: Codable, Sendable, Equatable {
    var caption: String? = nil
    /// Seconds to move from the previous step (from the user's view for the
    /// first step); 0 cuts.
    var transition: Double
    /// Seconds to stay once arrived.
    var hold: Double
    var camera: ProjectDemonstrationCamera? = nil
    /// The cut while the section is scripted; nil shows none.
    var section: ProjectRequestSection? = nil
    /// The complete solved pose by joint, followers included.
    var jointPositions: [String: Double]? = nil
    /// Display displacements in CAD-world millimetres by individual part ID,
    /// applied after the pose. Parts left out stay where the pose puts them.
    var explodeOffsets: [String: [Double]]? = nil
    /// Individual part IDs, never folders. Highlighted parts are never hidden.
    var hiddenPartIDs: [String]? = nil
    var ghostedPartIDs: [String]? = nil
    var highlight: [ProjectDemonstrationHighlightGroup]? = nil
    /// Measured at the step's pose.
    var dimensions: [ProjectDemonstrationDimension]? = nil

    /// Seconds from the start of its transition to the next step's.
    var span: Double { transition + hold }
}

/// A place in a demonstration's timeline: a step, and the seconds since its
/// transition started. A step has arrived once they reach its transition. The
/// step is part of it because one that holds for 0 seconds arrives at the
/// very time the next one starts.
struct ProjectDemonstrationMoment: Sendable, Equatable {
    var step: Int
    var elapsed: Double
}

/// The version a demonstration is staged on, and what its scripted aspects
/// start from when the first step leaves them unset.
struct ProjectDemonstrationVersion: Sendable {
    var revisionID: UUID
    /// The version's part hierarchy, which expands folders to their parts.
    var parts: [PartNode]
    /// The design's bounds as built, and each solid's.
    var bounds: [Double]
    var solidBounds: [Int: [Double]] = [:]
    /// The version's pose by joint, and the row-major placements it gives solids.
    var jointPositions: [String: Double] = [:]
    var solidTransforms: [Int: [Double]] = [:]

    init(revisionID: UUID, parts: [PartNode], bounds: [Double], solidBounds: [Int: [Double]] = [:],
         jointPositions: [String: Double] = [:], solidTransforms: [Int: [Double]] = [:]) {
        self.revisionID = revisionID
        self.parts = parts
        self.bounds = bounds
        self.solidBounds = solidBounds
        self.jointPositions = jointPositions
        self.solidTransforms = solidTransforms
    }

    /// The version `preview` shows at `pose`. Solid bounds are the viewport's:
    /// exact native bounds, or the triangles' for a preview without them.
    init(revisionID: UUID, parts: [PartNode], preview: PreviewMesh, pose: AssemblyPose?) {
        var solidBounds = [Int: [Double]]()
        for part in preview.topology?.parts ?? [] where part.bounds.count == 6 && part.bounds.allSatisfy(\.isFinite) {
            solidBounds[part.solidIndex] = part.bounds
        }
        // Triangles stand in only where a solid has no exact bounds.
        let triangles = solidBounds.count < preview.solids ? preview.triangleIndices.count / 3 : 0
        let owners = preview.triangleSolids?.count == triangles ? preview.triangleSolids : nil
        var low = [Int: SIMD3<Double>](), high = [Int: SIMD3<Double>]()
        for triangle in 0..<triangles {
            let solid = owners?[triangle] ?? 0
            guard solidBounds[solid] == nil else { continue }
            for corner in 0..<3 {
                let index = Int(preview.triangleIndices[triangle * 3 + corner])
                guard index * 3 + 2 < preview.positions.count else { continue }
                let point = SIMD3<Double>(preview.position(index))
                low[solid] = simd_min(low[solid] ?? point, point)
                high[solid] = simd_max(high[solid] ?? point, point)
            }
        }
        for (solid, minimum) in low {
            guard let maximum = high[solid] else { continue }
            solidBounds[solid] = [minimum.x, minimum.y, minimum.z, maximum.x, maximum.y, maximum.z]
        }
        self.init(revisionID: revisionID, parts: parts, bounds: preview.bounds, solidBounds: solidBounds,
                  jointPositions: pose?.positions ?? [:], solidTransforms: pose?.solidTransforms ?? [:])
    }

    /// What a camera's automatic fit frames, as `lad_render` fits the parts
    /// it shows (see `CADSceneView.configureAgentView`): the solids not
    /// `hidden`, where `placements` put them, or every solid when none is shown.
    func fittingBounds(hidden: Set<Int>, placements: [Int: [Double]]) -> [Double] {
        var matrices = [Int: simd_double4x4]()
        for (solid, values) in placements {
            // The viewport shows an invalid pose as built.
            guard solidBounds[solid] != nil, let matrix = ViewportRigidTransform.matrix(values) else { matrices = [:]; break }
            matrices[solid] = matrix
        }
        func union(_ solids: [Int]) -> [Double]? {
            let boxes = solids.compactMap { solid in
                solidBounds[solid].map { ViewportRigidTransform.bounds($0, matrix: matrices[solid] ?? matrix_identity_double4x4) }
            }
            guard !boxes.isEmpty else { return nil }
            return (0..<3).map { axis in boxes.map { $0[axis] }.min()! } + (0..<3).map { axis in boxes.map { $0[axis + 3] }.max()! }
        }
        let all = matrices.isEmpty ? bounds : union(Array(solidBounds.keys)) ?? bounds
        guard !hidden.isEmpty else { return all }
        return union(solidBounds.keys.filter { !hidden.contains($0) }) ?? all
    }

    /// The dimensions that read the distance between their ends where the
    /// pose puts them. A part can come back to where a step measured it, as a
    /// cam's follower does each turn, and stand elsewhere on the way.
    func holding(_ dimensions: [ProjectDemonstrationDimension]) -> [ProjectDemonstrationDimension] {
        guard !dimensions.isEmpty else { return [] }
        let owners = ProjectDemonstrationTargets.partSolids(in: parts)
        func placed(_ end: ProjectDemonstrationDimension.End) -> SIMD3<Double>? {
            guard end.point.count == 3, let index = end.solidIndex,
                  let solid = ProjectDemonstrationTargets.solid(index, partID: end.partID, owners: owners) else { return nil }
            let point = SIMD4(ProjectDemonstration.vector(end.point), 1)
            let shown = (solidTransforms[solid].flatMap(ViewportRigidTransform.matrix) ?? matrix_identity_double4x4) * point
            return SIMD3(shown.x, shown.y, shown.z)
        }
        return dimensions.filter { dimension in
            guard let from = placed(dimension.from), let to = placed(dimension.to) else { return true }
            // Less than a dimension's last digit.
            return abs(simd_distance(from, to) - dimension.value) < 0.005
        }
    }

    /// How far along its normal a plane moves to leave everything `frame`
    /// shows behind it: the design as built, and the shown parts where the
    /// pose and explode take them further. The margin is one percent of the
    /// design's diagonal.
    func distance(clearing section: ProjectRequestSection, showing frame: ProjectDemonstrationFrame) -> Double? {
        guard bounds.count == 6, bounds.allSatisfy(\.isFinite), section.normal.count == 3, section.origin.count == 3 else { return nil }
        let normal = ProjectDemonstration.vector(section.normal)
        guard simd_length(normal) > 1e-12 else { return nil }
        let unit = simd_normalize(normal)
        /// How far along the normal a box reaches where `matrix` puts it.
        func reach(_ box: [Double], _ matrix: simd_double4x4) -> Double {
            let along = matrix.transpose * SIMD4(unit, 0)
            return (0..<3).reduce(along.w) { $0 + max(box[$1] * along[$1], box[$1 + 3] * along[$1]) }
        }
        var farthest = reach(bounds, matrix_identity_double4x4)
        let hidden = ProjectDemonstrationTargets.solids(ofParts: frame.hiddenPartIDs ?? [], in: parts)
        let offsets = ProjectDemonstrationTargets.solidOffsets(frame.explodeOffsets, in: parts)
        for (solid, placement) in ProjectDemonstrationTargets.exploding(solidTransforms, by: offsets) where !hidden.contains(solid) {
            guard let box = solidBounds[solid], let matrix = ViewportRigidTransform.matrix(placement) else { continue }
            farthest = max(farthest, reach(box, matrix))
        }
        farthest = max(farthest - simd_dot(ProjectDemonstration.vector(section.origin), unit), 0)
        let diagonal = simd_length(SIMD3(bounds[3] - bounds[0], bounds[4] - bounds[1], bounds[5] - bounds[2]))
        return farthest + max(diagonal * 0.01, 1e-3)
    }
}

extension PreviewMesh {
    /// The whole design's bounds where `pose` places its parts, which the
    /// viewport fits and orbits.
    func bounds(at pose: AssemblyPose?) -> [Double] {
        guard let placements = pose?.solidTransforms, !placements.isEmpty else { return bounds }
        return ProjectDemonstrationVersion(revisionID: UUID(), parts: [], preview: self, pose: pose)
            .fittingBounds(hidden: [], placements: placements)
    }
}

/// A title plus ordered steps the agent stages with one assistant response,
/// shown in the viewport only when the user asks. A response carries up to
/// `maximumPerResponse`, in the order first staged, each bound to the version
/// the response ended on. Steps are resolved once, when staged; saved
/// demonstrations are trusted.
struct ProjectDemonstration: Codable, Sendable, Equatable {
    /// The agent's short ID for it among its response's demonstrations; nil
    /// for the default one, staged without an ID.
    var id: String? = nil
    var title: String
    /// The new version of a design response, or the unchanged current version of an answer.
    var revisionID: UUID
    /// Sorted; see `ProjectDemonstrationAspect`.
    var scriptedAspects: [ProjectDemonstrationAspect]
    var steps: [ProjectDemonstrationStep]

    static let maximumPerResponse = 5
    /// A response's demonstrations are saved in one record with it. They get
    /// half of what a record holds, and a sixteenth of all the design's.
    static let maximumEncodedBytesPerResponse = ProjectPackage.maximumMetadataRecordBytes / 2
    static let maximumIDLength = 32

    /// A short ID: letters, digits, hyphens and underscores.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= maximumIDLength &&
            id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
    }

    /// Whether two titles read the same to the user, who tells a response's demonstrations apart by title.
    static func titlesMatch(_ first: String, _ second: String) -> Bool {
        first.trimmingCharacters(in: .whitespacesAndNewlines)
            .compare(second.trimmingCharacters(in: .whitespacesAndNewlines), options: [.caseInsensitive]) == .orderedSame
    }

    /// Whether a title, caption or label reads as one line: no control
    /// characters or line or paragraph separators. Format characters, such as
    /// joiners and direction marks, belong to ordinary text.
    static func isOneLine(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { ![.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    static let maximumTitleLength = 120
    static let maximumCaptionLength = 200
    static let maximumSteps = 64
    static let maximumSeconds = 60.0
    /// Seconds a step that moves the camera, section or pose takes by default.
    static let defaultTransition = 1.0

    /// Reading time for a caption: one second plus one per 20 characters, at
    /// least two seconds.
    static func defaultHold(caption: String?) -> Double {
        max(2, 1 + Double(caption?.count ?? 0) / 20)
    }

    private static func isValidOffset(_ offset: [Double]) -> Bool {
        offset.count == 3 && offset.allSatisfy { $0.isFinite && abs($0) <= CameraRig.maximumCoordinate }
    }

    func scripts(_ aspect: ProjectDemonstrationAspect) -> Bool { scriptedAspects.contains(aspect) }

    // MARK: Resolution

    /// Resolves staged steps into saved ones: values carry forward, each
    /// scripted aspect the first step leaves unset starts neutral (fitted
    /// isometric camera, no section, the version's pose, every part shown,
    /// nothing highlighted), unset timing takes its default, and highlighted
    /// and dimensioned parts are taken out of the hidden ones. A step's camera
    /// is resolved like `lad_render`'s for the parts the step shows, where its
    /// pose and explode place them; the neutral camera frames the first
    /// step's. `solve` moves the pose before to a step's joint positions, given
    /// the driving joint, as `AssemblyMotion.move` does. A pose it cannot
    /// reach, or a part or folder ID naming no part with geometry, rejects the
    /// whole demonstration with an error naming the step and the item.
    ///
    /// Scripted dimensions resolve to empty lists: the caller measures the
    /// requests `dimensionRequests` carries to each step at the step's pose.
    /// A dimension between two parts of a design with joints holds the pose
    /// it is measured at, so it scripts the pose.
    static func resolve(title: String, steps specs: [ProjectDemonstrationStepSpec], version: ProjectDemonstrationVersion,
                        solve: ([String: Double], [String: Double], String?) throws -> AssemblyPose) throws -> ProjectDemonstration {
        var aspects = Set<ProjectDemonstrationAspect>()
        for spec in specs {
            if spec.camera != nil { aspects.insert(.camera) }
            if spec.section != nil { aspects.insert(.section) }
            if spec.jointPositions != nil { aspects.insert(.pose) }
            if spec.explode != nil { aspects.insert(.explode) }
            if spec.setsVisibility { aspects.insert(.visibility) }
            if spec.highlight != nil { aspects.insert(.highlight) }
            if let dimensions = spec.dimensions {
                aspects.insert(.dimensions)
                if !version.jointPositions.isEmpty, dimensions.contains(where: \.spansParts) { aspects.insert(.pose) }
            }
            guard spec.hide == nil || spec.showOnly == nil else {
                throw LADError.message("A demonstration step can hide parts or show only some parts, not both.")
            }
        }
        let leaves = ProjectDemonstrationTargets.partSolids(in: version.parts)
        let allParts = leaves.keys.sorted()
        var camera: ProjectDemonstrationCamera?
        var section: ProjectRequestSection?
        var positions = version.jointPositions, placements = version.solidTransforms
        var hidden = [String](), ghosted = [String]()
        var offsets = [String: [Double]]()
        var highlight = [ProjectDemonstrationHighlightGroup]()
        var dimensioned = Set<String>()
        let known = Set(version.parts.flatMap(\.flattened).map(\.id))
        var steps = [ProjectDemonstrationStep]()
        for (index, spec) in specs.enumerated() {
            /// The individual parts `ids` name; every ID must name a part with geometry.
            func parts(_ ids: [String], in field: String) throws -> [String] {
                for id in ids where ProjectDemonstrationTargets.parts([id], in: version.parts).isEmpty {
                    throw LADError.message("steps[\(index)]: ‘\(id)’ in \(field) " + (known.contains(id)
                        ? "is a part or folder without geometry." : "is not a part or folder of this design."))
                }
                return ProjectDemonstrationTargets.parts(ids, in: version.parts)
            }
            switch spec.section {
            case .off?: section = nil
            case .plane(let plane)?: section = plane
            case nil: break
            }
            if let requested = spec.jointPositions {
                do {
                    let pose = try solve(positions, requested, spec.drivingJoint)
                    positions = pose.positions
                    placements = pose.solidTransforms
                } catch let error as LADError {
                    throw LADError.message("steps[\(index)]: the assembly cannot reach jointPositions \(Self.describe(requested)): \(error.localizedDescription)")
                }
            }
            if let ids = spec.hide { hidden = try parts(ids, in: "hide") }
            if let ids = spec.showOnly {
                let shown = Set(try parts(ids, in: "showOnly"))
                hidden = allParts.filter { !shown.contains($0) }
            }
            if let ids = spec.ghost { ghosted = try parts(ids, in: "ghost") }
            if let groups = spec.explode {
                offsets = [:]
                for (number, group) in groups.enumerated() {
                    for part in try parts(group.parts, in: "explode[\(number)]") { offsets[part] = group.offset }
                }
                offsets = offsets.filter { $0.value.contains { $0 != 0 } }
            }
            if let groups = spec.highlight { highlight = groups }
            if let dimensions = spec.dimensions {
                dimensioned = Set(dimensions.flatMap { [$0.from.partID, $0.to.partID] }.compactMap { $0 })
            }
            let highlighted = highlight.reduce(into: dimensioned) { $0.formUnion($1.partIDs) }
            let hiddenParts = hidden.filter { !highlighted.contains($0) }
            if aspects.contains(.camera), spec.camera != nil || camera == nil {
                // Frame the parts the step shows, where it shows them.
                let shown = version.fittingBounds(
                    hidden: aspects.contains(.visibility) ? ProjectDemonstrationTargets.solids(ofParts: hiddenParts, in: version.parts) : [],
                    placements: ProjectDemonstrationTargets.exploding(placements, by: ProjectDemonstrationTargets.solidOffsets(
                        aspects.contains(.explode) ? offsets : nil, in: version.parts)))
                do { camera = try (spec.camera ?? ProjectDemonstrationCameraRequest()).resolved(bounds: shown) }
                catch let error as LADError { throw LADError.message("steps[\(index)]: camera: \(error.localizedDescription)") }
            }
            let caption = spec.caption.flatMap { $0.isEmpty ? nil : $0 }
            steps.append(ProjectDemonstrationStep(
                caption: caption,
                transition: spec.transition ?? (spec.setsMotion ? defaultTransition : 0),
                hold: spec.hold ?? defaultHold(caption: caption),
                camera: aspects.contains(.camera) ? camera : nil,
                section: aspects.contains(.section) ? section : nil,
                jointPositions: aspects.contains(.pose) ? positions : nil,
                explodeOffsets: aspects.contains(.explode) ? offsets : nil,
                hiddenPartIDs: aspects.contains(.visibility) ? hiddenParts : nil,
                ghostedPartIDs: aspects.contains(.visibility) ? ghosted : nil,
                highlight: aspects.contains(.highlight) ? highlight : nil,
                dimensions: aspects.contains(.dimensions) ? [] : nil))
        }
        let demonstration = ProjectDemonstration(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 revisionID: version.revisionID, scriptedAspects: aspects.sorted(), steps: steps)
        try demonstration.validate()
        return demonstration
    }

    /// Joint positions for an error message, sorted by joint.
    static func describe(_ positions: [String: Double]) -> String {
        "{" + positions.sorted { $0.key < $1.key }.map { "\($0.key): \(String(format: "%g", $0.value))" }
            .joined(separator: ", ") + "}"
    }

    /// A pose playback asks the solver for: `fraction` of the eased way
    /// into `step`, from the version's pose into the first step, or from the
    /// last step's when it plays again.
    struct PoseSample: Equatable {
        var step: Int
        var fraction: Double
        var playingAgain = false
        var jointPositions: [String: Double]
        /// Joints the transition moves.
        var moving: Set<String> = []

        /// Why a demonstration whose playback would meet this pose is rejected.
        func unreachable(_ reason: String) -> String {
            guard fraction < 1 else {
                return "steps[\(step)]: the assembly cannot reach this step's pose \(ProjectDemonstration.describe(jointPositions)): \(reason)"
            }
            let easing = playingAgain ? "easing from the last step's pose when the demonstration plays again"
                : step == 0 ? "easing in from the design's own pose" : "easing from the previous step's pose"
            let at = ProjectDemonstration.describe(jointPositions.filter { moving.contains($0.key) })
            return "steps[\(step)]: \(easing) passes through a pose the assembly cannot reach, \(Int((fraction * 100).rounded()))% of the way, at \(at): \(reason) Choose poses the assembly can move between directly, or add a step between them."
        }
    }

    /// Every distinct pose playback solves while the pose is scripted: each
    /// step's, and `count` evenly spaced along each transition that moves the
    /// pose, eased in from `entry` and, when it plays again, from the last
    /// step. Playback eases joints as `frame(at:)` does and solves each pose
    /// with no driving joint; staging solves these the same way so that
    /// playback never meets one it cannot show.
    func poseSamples(entry: [String: Double], count: Int = 48) -> [PoseSample] {
        guard scripts(.pose) else { return [] }
        var samples = [PoseSample](), seen = Set<[String: Double]>()
        func add(step: Int, from: [String: Double]?, playingAgain: Bool = false) {
            guard let to = steps[step].jointPositions else { return }
            let start = Self.easedPositions(from: from ?? to, to: to, eased: 0)
            let moving = Set(to.keys.filter { start[$0] != to[$0] })
            let moves = steps[step].transition > 0 && !moving.isEmpty
            for index in (moves ? 1 : count)...count {
                let fraction = Double(index) / Double(count)
                let positions = Self.easedPositions(from: start, to: to, eased: fraction)
                if seen.insert(positions).inserted {
                    samples.append(PoseSample(step: step, fraction: fraction, playingAgain: playingAgain, jointPositions: positions,
                                              moving: moving))
                }
            }
        }
        for index in steps.indices { add(step: index, from: index > 0 ? steps[index - 1].jointPositions : entry) }
        if steps.count > 1 { add(step: 0, from: steps[steps.count - 1].jointPositions, playingAgain: true) }
        return samples
    }

    /// The joint positions `eased` of the way from `from` to `to`, for the
    /// joints `to` sets; a joint `from` leaves out starts where it ends.
    static func easedPositions(from: [String: Double], to: [String: Double], eased: Double) -> [String: Double] {
        to.reduce(into: [:]) { result, joint in
            let start = from[joint.key] ?? joint.value
            result[joint.key] = eased >= 1 ? joint.value : start + (joint.value - start) * eased
        }
    }

    /// The dimensions each step shows, carried forward from the step that last set them.
    static func dimensionRequests(_ specs: [ProjectDemonstrationStepSpec]) -> [[ProjectDemonstrationDimension.Request]] {
        var carried = [ProjectDemonstrationDimension.Request]()
        return specs.map { spec in
            if let dimensions = spec.dimensions { carried = dimensions }
            return carried
        }
    }

    /// Staging limits. Saved demonstrations are trusted and never validated again.
    func validate() throws {
        func text(_ value: String, maximum: Int) -> Bool {
            !value.isEmpty && value.count <= maximum && Self.isOneLine(value)
        }
        func seconds(_ value: Double) -> Bool { value.isFinite && (0...Self.maximumSeconds).contains(value) }
        guard text(title, maximum: Self.maximumTitleLength) else {
            throw LADError.message("A demonstration needs a one-line title of at most \(Self.maximumTitleLength) characters.")
        }
        guard id.map(Self.isValidID) ?? true else {
            throw LADError.message("A demonstration's id is 1 to \(Self.maximumIDLength) letters, digits, hyphens or underscores.")
        }
        guard (1...Self.maximumSteps).contains(steps.count) else {
            throw LADError.message("A demonstration has 1 to \(Self.maximumSteps) steps.")
        }
        for (index, step) in steps.enumerated() {
            let number = index + 1
            guard step.caption.map({ text($0, maximum: Self.maximumCaptionLength) }) ?? true else {
                throw LADError.message("Step \(number)'s caption must be one line of plain text, at most \(Self.maximumCaptionLength) characters.")
            }
            guard seconds(step.transition), seconds(step.hold) else {
                throw LADError.message("Step \(number)'s transition and hold must be 0 to \(Int(Self.maximumSeconds)) seconds.")
            }
            guard step.camera.map(\.isValid) ?? true, step.section.map({ $0.plane != nil }) ?? true,
                  (step.jointPositions ?? [:]).allSatisfy({ !$0.key.isEmpty && $0.value.isFinite && abs($0.value) <= 1e9 }) else {
                throw LADError.message("Step \(number) has an invalid camera, section or pose.")
            }
            guard (step.explodeOffsets ?? [:]).allSatisfy({ !$0.key.isEmpty && Self.isValidOffset($0.value) }) else {
                throw LADError.message("Step \(number) has an invalid explode offset.")
            }
            for group in step.highlight ?? [] {
                guard group.label.map(ProjectDemonstrationHighlightGroup.isLabel) ?? true,
                      !group.parts.isEmpty || !group.features.isEmpty else {
                    throw LADError.message("Step \(number) has an empty highlight or a label longer than \(ProjectDemonstrationHighlightGroup.maximumLabelLength) characters.")
                }
            }
            func end(_ end: ProjectDemonstrationDimension.End) -> Bool {
                (end.part == nil) != (end.feature == nil) && end.point.count == 3 &&
                    end.point.allSatisfy { $0.isFinite && abs($0) <= CameraRig.maximumCoordinate }
            }
            guard (step.dimensions ?? []).count <= ProjectDemonstrationDimension.maximumPerStep,
                  (step.dimensions ?? []).allSatisfy({ dimension in
                      dimension.label.map(ProjectDemonstrationHighlightGroup.isLabel) ?? true &&
                          end(dimension.from) && end(dimension.to) && dimension.value.isFinite && dimension.value >= 0
                  }) else {
                throw LADError.message("Step \(number) has more than \(ProjectDemonstrationDimension.maximumPerStep) dimensions, an unmeasured one or a label longer than \(ProjectDemonstrationHighlightGroup.maximumLabelLength) characters.")
            }
        }
    }

    // MARK: Timing

    /// When each step's transition starts, in seconds from the beginning.
    var stepStartTimes: [Double] {
        var time = 0.0
        return steps.map { step in
            defer { time += step.span }
            return time
        }
    }

    var duration: Double { steps.reduce(0) { $0 + $1.transition + $1.hold } }

    /// The moment `time` seconds from the beginning, held within the
    /// timeline. Where a step ends, it is the next one's start.
    func moment(at time: Double) -> ProjectDemonstrationMoment {
        moment(ProjectDemonstrationMoment(step: 0, elapsed: 0), advancedBy: time.isFinite ? max(time, 0) : 0)
    }

    /// The moment `transitionProgress` of the way into the step's
    /// transition; 1 is the moment it arrives.
    func moment(ofStep index: Int, transitionProgress: Double = 1) -> ProjectDemonstrationMoment {
        ProjectDemonstrationMoment(step: index, elapsed: steps[index].transition * min(max(transitionProgress, 0), 1))
    }

    /// `moment` after playing on for `seconds`; the last step holds at its end.
    func moment(_ moment: ProjectDemonstrationMoment, advancedBy seconds: Double) -> ProjectDemonstrationMoment {
        var moment = moment
        moment.elapsed += seconds
        while moment.step < steps.count - 1, moment.elapsed >= steps[moment.step].span {
            moment.elapsed -= steps[moment.step].span
            moment.step += 1
        }
        return isEnd(moment) ? end : moment
    }

    /// The last step's end, where the timeline stops.
    var end: ProjectDemonstrationMoment {
        ProjectDemonstrationMoment(step: max(steps.count - 1, 0), elapsed: steps.last?.span ?? 0)
    }

    func isEnd(_ moment: ProjectDemonstrationMoment) -> Bool {
        moment.step == end.step && moment.elapsed >= end.elapsed
    }

    /// Seconds from the beginning to `moment`.
    func time(at moment: ProjectDemonstrationMoment) -> Double {
        steps.prefix(moment.step).reduce(0) { $0 + $1.span } + moment.elapsed
    }

    // MARK: Frames

    /// What the viewport shows at `moment`. The first step eases in from
    /// `entry`. `version`, with the placements shown at the moment, places a
    /// cut sliding in or out from outside everything shown; without it the
    /// cut appears and disappears. A saved camera or offset that staging
    /// would have refused is left out.
    func frame(at moment: ProjectDemonstrationMoment, entry: ProjectDemonstrationEntry = .init(),
               version: ProjectDemonstrationVersion? = nil) -> ProjectDemonstrationFrame {
        guard !steps.isEmpty else {
            return ProjectDemonstrationFrame(step: 0, stepProgress: 1, transitionProgress: 1, highlight: [])
        }
        let index = moment.step, step = steps[index]
        let stepProgress = step.span > 0 ? min(max(moment.elapsed / step.span, 0), 1) : 1
        let progress = step.transition > 0 ? min(max(moment.elapsed / step.transition, 0), 1) : 1
        let eased = progress * progress * (3 - 2 * progress)
        let previous = index > 0 ? steps[index - 1] : nil
        // A dimension holds only at the pose it was measured at: on the way to
        // a step, only those the previous step showed unchanged stay, while
        // the pose keeps their distance.
        var dimensions = step.dimensions ?? []
        if progress < 1, !dimensions.isEmpty {
            let shown = previous?.dimensions ?? []
            dimensions.removeAll { !shown.contains($0) }
            if let version { dimensions = version.holding(dimensions) }
        }
        var frame = ProjectDemonstrationFrame(step: index, stepProgress: stepProgress, transitionProgress: progress,
                                              caption: step.caption, highlight: step.highlight ?? [], dimensions: dimensions)
        frame.hiddenPartIDs = step.hiddenPartIDs
        frame.ghostedPartIDs = step.ghostedPartIDs
        if let camera = step.camera, camera.isValid {
            let from = index > 0 ? previous?.camera.flatMap { $0.isValid ? $0 : nil } : entry.camera.map(ProjectDemonstrationCamera.init)
            if let from, progress < 1 {
                var base = entry.camera ?? CameraRig()
                if entry.camera == nil {
                    base.orbitCenter = version.flatMap { Self.center($0.bounds) } ?? camera.rig().target
                }
                frame.camera = ProjectDemonstrationCamera(CameraTransition(from: from.rig(on: base), to: camera.rig(on: base))
                    .rig(at: progress))
            } else {
                frame.camera = camera
            }
        }
        if scripts(.pose), let target = step.jointPositions {
            let from = index > 0 ? previous?.jointPositions ?? target : entry.jointPositions
            frame.jointPositions = Self.easedPositions(from: from, to: target, eased: eased)
        }
        if scripts(.explode) {
            let target = (step.explodeOffsets ?? [:]).filter { Self.isValidOffset($0.value) }
            let from = (index > 0 ? previous?.explodeOffsets ?? [:] : entry.explodeOffsets).filter { Self.isValidOffset($0.value) }
            frame.explodeOffsets = Set(target.keys).union(from.keys).reduce(into: [:]) { result, part in
                let start = from[part] ?? [0, 0, 0], end = target[part] ?? [0, 0, 0]
                let offset = eased >= 1 ? end : (0..<3).map { start[$0] + (end[$0] - start[$0]) * eased }
                if offset.contains(where: { $0 != 0 }) { result[part] = offset }
            }
        }
        if scripts(.section) {
            let from = index > 0 ? previous?.section : entry.section
            frame.section = Self.section(from: from, to: step.section, eased: eased) { [frame] in
                version?.distance(clearing: $0, showing: frame)
            }
        }
        return frame
    }

    private static func center(_ bounds: [Double]) -> SIMD3<Double>? {
        guard bounds.count == 6, bounds.allSatisfy(\.isFinite) else { return nil }
        return SIMD3((bounds[0] + bounds[3]) / 2, (bounds[1] + bounds[4]) / 2, (bounds[2] + bounds[5]) / 2)
    }

    /// A cut slides in from outside the design, as far as `outside` says, and
    /// out again; a parallel cut slides to its new offset; any other change
    /// cuts at the start.
    private static func section(from: ProjectRequestSection?, to: ProjectRequestSection?, eased: Double,
                                outside: (ProjectRequestSection) -> Double?) -> ProjectRequestSection? {
        guard from != to, eased < 1 else { return to }
        switch (from, to) {
        case (nil, let to?):
            guard let distance = outside(to) else { return to }
            return sliding(to, by: distance * (1 - eased))
        case (let from?, nil):
            guard let distance = outside(from) else { return nil }
            return sliding(from, by: distance * eased)
        case (let from?, let to?):
            let a = vector(from.normal), b = vector(to.normal)
            guard simd_length(a) > 0, simd_length(b) > 0,
                  simd_dot(simd_normalize(a), simd_normalize(b)) > 1 - 1e-9 else { return to }
            let offset = simd_dot(vector(from.origin) - vector(to.origin), simd_normalize(b))
            return sliding(to, by: offset * (1 - eased))
        case (nil, nil):
            return nil
        }
    }

    private static func sliding(_ section: ProjectRequestSection, by distance: Double) -> ProjectRequestSection {
        guard distance != 0 else { return section }
        let unit = simd_normalize(vector(section.normal))
        let origin = vector(section.origin) + unit * distance
        var moved = section
        moved.origin = [origin.x, origin.y, origin.z]
        return moved
    }

    fileprivate static func vector(_ values: [Double]) -> SIMD3<Double> {
        values.count == 3 ? SIMD3(values[0], values[1], values[2]) : .zero
    }
}

/// The view a demonstration starts from: the user's camera, section and
/// pose, and no explode unless it plays again from its own end. The first
/// step eases in from it; a missing camera cuts to the first step's. The
/// camera orbits about the design (see `PreviewMesh.bounds(at:)`), and so
/// does every move between steps, which keeps the design framed on the way.
struct ProjectDemonstrationEntry: Sendable {
    var camera: CameraRig? = nil
    var section: ProjectRequestSection? = nil
    var jointPositions: [String: Double] = [:]
    var explodeOffsets: [String: [Double]] = [:]
}

/// What the viewport shows at one moment of a demonstration. Unscripted
/// aspects are nil, or empty for the highlight, and stay the user's.
struct ProjectDemonstrationFrame: Sendable, Equatable {
    var step: Int
    /// The elapsed share of the step's transition and hold.
    var stepProgress: Double
    /// The elapsed share of the step's transition; 1 once it has arrived.
    var transitionProgress: Double
    var caption: String? = nil
    var camera: ProjectDemonstrationCamera? = nil
    /// The cut while the section is scripted; nil shows none.
    var section: ProjectRequestSection? = nil
    var jointPositions: [String: Double]? = nil
    /// Display displacements by part while the explode is scripted.
    var explodeOffsets: [String: [Double]]? = nil
    var hiddenPartIDs: [String]? = nil
    var ghostedPartIDs: [String]? = nil
    var highlight: [ProjectDemonstrationHighlightGroup]
    var dimensions: [ProjectDemonstrationDimension] = []
}

/// Finds a demonstration's parts in a version's current hierarchy, whose
/// replay may have enumerated solids in another order.
enum ProjectDemonstrationTargets {
    /// Solids of each part with geometry, by part ID.
    static func partSolids(in nodes: [PartNode]) -> [String: [Int]] {
        var result: [String: [Int]] = [:]
        for node in nodes.flatMap(\.flattened) where !node.solidIndices.isEmpty { result[node.id] = node.solidIndices }
        return result
    }

    /// The individual parts `ids` name, folders expanded, in hierarchy order.
    static func parts(_ ids: [String], in nodes: [PartNode]) -> [String] {
        let wanted = Set(ids)
        var result = [String](), seen = Set<String>()
        func visit(_ nodes: [PartNode], included: Bool) {
            for node in nodes {
                let inside = included || wanted.contains(node.id)
                if inside, !node.solidIndices.isEmpty, seen.insert(node.id).inserted { result.append(node.id) }
                visit(node.children ?? [], included: inside)
            }
        }
        visit(nodes, included: false)
        return result
    }

    /// Solids of the named parts; unknown IDs are left out.
    static func solids(ofParts ids: [String], in nodes: [PartNode]) -> Set<Int> {
        let owners = partSolids(in: nodes)
        return Set(ids.flatMap { owners[$0] ?? [] })
    }

    /// Explode offsets by solid; unknown parts are left out.
    static func solidOffsets(_ offsets: [String: [Double]]?, in nodes: [PartNode]) -> [Int: SIMD3<Double>] {
        guard let offsets, !offsets.isEmpty else { return [:] }
        let owners = partSolids(in: nodes)
        var result = [Int: SIMD3<Double>]()
        for (part, offset) in offsets where offset.count == 3 {
            for solid in owners[part] ?? [] { result[solid] = SIMD3(offset[0], offset[1], offset[2]) }
        }
        return result
    }

    /// Row-major rigid placements displaced by explode offsets, which apply
    /// after the pose.
    static func exploding(_ transforms: [Int: [Double]], by offsets: [Int: SIMD3<Double>]) -> [Int: [Double]] {
        guard !offsets.isEmpty else { return transforms }
        var result = transforms
        for (solid, offset) in offsets {
            var matrix = result[solid] ?? AssemblyPose.identityTransform
            guard matrix.count == 16 else { continue }
            matrix[3] += offset.x
            matrix[7] += offset.y
            matrix[11] += offset.z
            result[solid] = matrix
        }
        return result
    }

    /// The recorded solid, or the part's only solid when a replay reordered
    /// them; nil when the part no longer exists or is ambiguous.
    static func solid(_ index: Int, partID: String?, owners: [String: [Int]]) -> Int? {
        guard let partID, let owned = owners[partID] else { return index }
        if owned.contains(index) { return index }
        return owned.count == 1 ? owned[0] : nil
    }
}

/// A demonstration on screen, as `AppState.showDemonstration` shows it.
/// Session-only: never saved, never restored on reopen.
struct ProjectDemonstrationDisplay: Equatable {
    /// Distinguishes one showing from the next, even of the same demonstration.
    let id = UUID()
    let responseMessageID: UUID
    /// Its place among the response's demonstrations.
    let index: Int
    let demonstration: ProjectDemonstration
    /// Where its timeline is.
    var moment: ProjectDemonstrationMoment
    var frame: ProjectDemonstrationFrame
    /// The frame in the displayed geometry's solids: hidden while visibility
    /// is scripted (nil otherwise), ghosted, and highlighted.
    var hiddenSolids: Set<Int>? = nil
    var ghostedSolids: Set<Int> = []
    var highlight = CADAgentHighlight()
    /// The frame's explode offsets by solid.
    var solidOffsets: [Int: SIMD3<Double>] = [:]
    /// The latest solved frame pose while the pose is scripted, and the
    /// positions it solved; the viewport keeps the previous pose meanwhile.
    var pose: AssemblyPose? = nil
    var poseRequest: [String: Double]? = nil
    /// Whether the timeline advances by itself.
    var isPlaying = false
    /// The user moved the camera away from a scripted one; Play eases back.
    var leftScriptedCamera = false
    /// An ease from the shown camera to the scripted one, during which the
    /// timeline holds.
    var cameraReturn: ProjectDemonstrationCameraReturn? = nil

    /// Seconds into the timeline, within 0...duration.
    var time: Double { demonstration.time(at: moment) }
    /// Whether the timeline has reached its end, holding the last frame.
    var isAtEnd: Bool { demonstration.isEnd(moment) }

    /// The scripted camera the viewport shows, on its way back from the
    /// user's while it eases. Reduce Motion cuts to each step's camera
    /// instead of flying between them.
    func viewportCamera(reducingMotion: Bool) -> ProjectDemonstrationCamera? {
        var camera = frame.camera
        if reducingMotion, camera != nil { camera = demonstration.steps[frame.step].camera }
        if let scripted = camera, let cameraReturn { return cameraReturn.camera(toward: scripted) }
        return camera
    }
}

/// Eases the viewport from the camera the user left to the scripted one.
struct ProjectDemonstrationCameraReturn: Equatable {
    var from: ProjectDemonstrationCamera
    /// Seconds elapsed of `duration`.
    var elapsed = 0.0
    var duration: Double

    var progress: Double { duration > 0 ? min(max(elapsed / duration, 0), 1) : 1 }

    /// The camera shown on the way to `scripted`.
    func camera(toward scripted: ProjectDemonstrationCamera) -> ProjectDemonstrationCamera {
        guard progress < 1 else { return scripted }
        var base = CameraRig()
        base.orbitCenter = scripted.rig().target
        return ProjectDemonstrationCamera(CameraTransition(from: from.rig(on: base), to: scripted.rig(on: base)).rig(at: progress))
    }
}
