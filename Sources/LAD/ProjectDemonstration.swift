import Foundation
import simd

/// What a demonstration step can script. An aspect is scripted when any
/// step sets it. While a demonstration shows, the viewport takes over its
/// scripted aspects and leaves every other aspect to the user.
enum ProjectDemonstrationAspect: String, Codable, Sendable, CaseIterable, Comparable {
    case camera, section, pose, visibility, highlight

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

    /// The `lad_render` camera that renders this view.
    var agentCamera: CADAgentCamera { CADAgentCamera.reproducing(rig()) }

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
        target.count == 3 && target.allSatisfy { $0.isFinite && abs($0) <= CADAgentCamera.maximumCoordinate } &&
            [yaw, elevation, roll].allSatisfy { $0.isFinite && abs($0) <= 1e6 } &&
            distance.isFinite && distance > 0 && distance <= 1e9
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

    /// Part IDs of the highlighted parts and of the parts owning highlighted features.
    var partIDs: Set<String> { Set(parts.map(\.partID)).union(features.compactMap(\.partID)) }
}

/// A step as the agent stages it. Every aspect is optional; a value carries
/// forward to later steps until another step sets it. Values are already in
/// the version's terms: cameras and section planes resolved from the
/// `lad_render` vocabulary, highlight targets recorded with their part IDs.
struct ProjectDemonstrationStepSpec: Sendable, Equatable {
    enum Section: Sendable, Equatable {
        case off
        case plane(ProjectRequestSection)
    }

    var camera: ProjectDemonstrationCamera? = nil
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
    var highlight: [ProjectDemonstrationHighlightGroup]? = nil
    var caption: String? = nil
    /// Seconds to move from the previous step; 0 cuts.
    var transition: Double? = nil
    /// Seconds to stay once arrived.
    var hold: Double? = nil

    var setsVisibility: Bool { hide != nil || showOnly != nil || ghost != nil }
    /// Whether the step moves something the transition can ease.
    var setsMotion: Bool { camera != nil || section != nil || jointPositions != nil }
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
    /// Individual part IDs, never folders. Highlighted parts are never hidden.
    var hiddenPartIDs: [String]? = nil
    var ghostedPartIDs: [String]? = nil
    var highlight: [ProjectDemonstrationHighlightGroup]? = nil
}

/// The version a demonstration is staged on, and what its scripted aspects
/// start from when the first step leaves them unset.
struct ProjectDemonstrationVersion: Sendable {
    var revisionID: UUID
    /// The version's part hierarchy, which expands folders to their parts.
    var parts: [PartNode]
    /// The fitted isometric camera (see `ProjectDemonstrationCamera.fittedIsometric`).
    var camera: ProjectDemonstrationCamera
    /// The version's pose by joint.
    var jointPositions: [String: Double] = [:]
}

/// A title plus ordered steps the agent stages with one assistant response,
/// shown in the viewport only when the user asks. It is bound to the version
/// the response ended on. Steps are resolved once, when staged; saved
/// demonstrations are trusted.
struct ProjectDemonstration: Codable, Sendable, Equatable {
    var title: String
    /// The new version of a design response, or the unchanged current version of an answer.
    var revisionID: UUID
    /// Sorted; see `ProjectDemonstrationAspect`.
    var scriptedAspects: [ProjectDemonstrationAspect]
    var steps: [ProjectDemonstrationStep]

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

    func scripts(_ aspect: ProjectDemonstrationAspect) -> Bool { scriptedAspects.contains(aspect) }

    // MARK: Resolution

    /// Resolves staged steps into saved ones: values carry forward, each
    /// scripted aspect the first step leaves unset starts neutral (fitted
    /// isometric camera, no section, the version's pose, every part shown,
    /// nothing highlighted), unset timing takes its default, and highlighted
    /// parts are taken out of the hidden ones. `solve` completes a requested
    /// pose, given the driving joint, as `AssemblyMotion.solve` does.
    /// Unknown part IDs are left out.
    static func resolve(title: String, steps specs: [ProjectDemonstrationStepSpec], version: ProjectDemonstrationVersion,
                        solve: ([String: Double], String?) throws -> [String: Double]) throws -> ProjectDemonstration {
        var aspects = Set<ProjectDemonstrationAspect>()
        for spec in specs {
            if spec.camera != nil { aspects.insert(.camera) }
            if spec.section != nil { aspects.insert(.section) }
            if spec.jointPositions != nil { aspects.insert(.pose) }
            if spec.setsVisibility { aspects.insert(.visibility) }
            if spec.highlight != nil { aspects.insert(.highlight) }
            guard spec.hide == nil || spec.showOnly == nil else {
                throw LADError.message("A demonstration step can hide parts or show only some parts, not both.")
            }
        }
        let leaves = ProjectDemonstrationTargets.partSolids(in: version.parts)
        let allParts = leaves.keys.sorted()
        var camera = version.camera
        var section: ProjectRequestSection?
        var positions = version.jointPositions
        var hidden = [String](), ghosted = [String]()
        var highlight = [ProjectDemonstrationHighlightGroup]()
        var steps = [ProjectDemonstrationStep]()
        for spec in specs {
            if let value = spec.camera { camera = value }
            switch spec.section {
            case .off?: section = nil
            case .plane(let plane)?: section = plane
            case nil: break
            }
            if let requested = spec.jointPositions {
                positions = try solve(positions.merging(requested) { $1 }, spec.drivingJoint)
            }
            if let ids = spec.hide { hidden = ProjectDemonstrationTargets.parts(ids, in: version.parts) }
            if let ids = spec.showOnly {
                let shown = Set(ProjectDemonstrationTargets.parts(ids, in: version.parts))
                hidden = allParts.filter { !shown.contains($0) }
            }
            if let ids = spec.ghost { ghosted = ProjectDemonstrationTargets.parts(ids, in: version.parts) }
            if let groups = spec.highlight { highlight = groups }
            let highlighted = highlight.reduce(into: Set<String>()) { $0.formUnion($1.partIDs) }
            let caption = spec.caption.flatMap { $0.isEmpty ? nil : $0 }
            steps.append(ProjectDemonstrationStep(
                caption: caption,
                transition: spec.transition ?? (spec.setsMotion ? defaultTransition : 0),
                hold: spec.hold ?? defaultHold(caption: caption),
                camera: aspects.contains(.camera) ? camera : nil,
                section: aspects.contains(.section) ? section : nil,
                jointPositions: aspects.contains(.pose) ? positions : nil,
                hiddenPartIDs: aspects.contains(.visibility) ? hidden.filter { !highlighted.contains($0) } : nil,
                ghostedPartIDs: aspects.contains(.visibility) ? ghosted : nil,
                highlight: aspects.contains(.highlight) ? highlight : nil))
        }
        let demonstration = ProjectDemonstration(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                                 revisionID: version.revisionID, scriptedAspects: aspects.sorted(), steps: steps)
        try demonstration.validate()
        return demonstration
    }

    /// Staging limits. Saved demonstrations are trusted and never validated again.
    func validate() throws {
        func text(_ value: String, maximum: Int) -> Bool {
            !value.isEmpty && value.count <= maximum &&
                value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
        func seconds(_ value: Double) -> Bool { value.isFinite && (0...Self.maximumSeconds).contains(value) }
        guard text(title, maximum: Self.maximumTitleLength) else {
            throw LADError.message("A demonstration needs a one-line title of at most \(Self.maximumTitleLength) characters.")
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
            for group in step.highlight ?? [] {
                guard group.label.map({ text($0, maximum: ProjectDemonstrationHighlightGroup.maximumLabelLength) }) ?? true,
                      !group.parts.isEmpty || !group.features.isEmpty else {
                    throw LADError.message("Step \(number) has an empty highlight or a label longer than \(ProjectDemonstrationHighlightGroup.maximumLabelLength) characters.")
                }
            }
        }
    }

    // MARK: Timing

    /// When each step's transition starts, in seconds from the beginning.
    var stepStartTimes: [Double] {
        var time = 0.0
        return steps.map { step in
            defer { time += step.transition + step.hold }
            return time
        }
    }

    var duration: Double { steps.reduce(0) { $0 + $1.transition + $1.hold } }

    /// The step shown at `time`; the last step holds after the end.
    func step(at time: Double) -> Int {
        let starts = stepStartTimes
        return starts.lastIndex { $0 <= time } ?? 0
    }

    /// The moment `transitionProgress` of the way into the step's transition;
    /// 1 is the moment it arrives.
    func time(ofStep index: Int, transitionProgress: Double = 1) -> Double {
        guard steps.indices.contains(index) else { return index < 0 ? 0 : duration }
        return stepStartTimes[index] + steps[index].transition * min(max(transitionProgress, 0), 1)
    }

    // MARK: Frames

    /// What the viewport shows at `time` seconds. The first step eases in from
    /// `entry`. `bounds`, the version's design bounds, place a cut sliding in
    /// or out from outside the design; without them it cuts in and out.
    func frame(at time: Double, entry: ProjectDemonstrationEntry = .init(), bounds: [Double]? = nil) -> ProjectDemonstrationFrame {
        guard !steps.isEmpty else {
            return ProjectDemonstrationFrame(step: 0, stepProgress: 1, transitionProgress: 1, highlight: [])
        }
        let index = step(at: time)
        let step = steps[index], start = stepStartTimes[index]
        let span = step.transition + step.hold
        let stepProgress = span > 0 ? min(max((time - start) / span, 0), 1) : 1
        let progress = step.transition > 0 ? min(max((time - start) / step.transition, 0), 1) : 1
        let eased = progress * progress * (3 - 2 * progress)
        let previous = index > 0 ? steps[index - 1] : nil
        var frame = ProjectDemonstrationFrame(step: index, stepProgress: stepProgress, transitionProgress: progress,
                                              caption: step.caption, highlight: step.highlight ?? [])
        frame.hiddenPartIDs = step.hiddenPartIDs
        frame.ghostedPartIDs = step.ghostedPartIDs
        if let camera = step.camera {
            let from = index > 0 ? previous?.camera : entry.camera.map(ProjectDemonstrationCamera.init)
            if let from, progress < 1 {
                var base = entry.camera ?? CameraRig()
                if entry.camera == nil {
                    base.orbitCenter = bounds.flatMap(Self.center) ?? camera.rig().target
                }
                frame.camera = ProjectDemonstrationCamera(CameraTransition(from: from.rig(on: base), to: camera.rig(on: base))
                    .rig(at: progress))
            } else {
                frame.camera = camera
            }
        }
        if scripts(.pose), let target = step.jointPositions {
            let from = index > 0 ? previous?.jointPositions ?? target : entry.jointPositions
            frame.jointPositions = target.reduce(into: [:]) { result, joint in
                let start = from[joint.key] ?? joint.value
                result[joint.key] = eased >= 1 ? joint.value : start + (joint.value - start) * eased
            }
        }
        if scripts(.section) {
            let from = index > 0 ? previous?.section : entry.section
            frame.section = Self.section(from: from, to: step.section, eased: eased, bounds: bounds)
        }
        return frame
    }

    private static func center(_ bounds: [Double]) -> SIMD3<Double>? {
        guard bounds.count == 6, bounds.allSatisfy(\.isFinite) else { return nil }
        return SIMD3((bounds[0] + bounds[3]) / 2, (bounds[1] + bounds[4]) / 2, (bounds[2] + bounds[5]) / 2)
    }

    /// A cut slides in from outside the design and out again; a parallel cut
    /// slides to its new offset; any other change cuts at the start.
    private static func section(from: ProjectRequestSection?, to: ProjectRequestSection?, eased: Double,
                                bounds: [Double]?) -> ProjectRequestSection? {
        guard from != to, eased < 1 else { return to }
        switch (from, to) {
        case (nil, let to?):
            guard let outside = outside(to, bounds: bounds) else { return to }
            return sliding(to, by: outside * (1 - eased))
        case (let from?, nil):
            guard let outside = outside(from, bounds: bounds) else { return nil }
            return sliding(from, by: outside * eased)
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

    /// How far along its normal a plane moves to leave the whole design
    /// behind it, with a margin of one percent of the design's diagonal.
    private static func outside(_ section: ProjectRequestSection, bounds: [Double]?) -> Double? {
        guard let bounds, bounds.count == 6, bounds.allSatisfy(\.isFinite), section.normal.count == 3,
              section.origin.count == 3 else { return nil }
        let normal = vector(section.normal)
        guard simd_length(normal) > 1e-12 else { return nil }
        let unit = simd_normalize(normal), origin = vector(section.origin)
        var farthest = -Double.infinity
        for x in [bounds[0], bounds[3]] {
            for y in [bounds[1], bounds[4]] {
                for z in [bounds[2], bounds[5]] { farthest = max(farthest, simd_dot(SIMD3(x, y, z) - origin, unit)) }
            }
        }
        let diagonal = simd_length(SIMD3(bounds[3] - bounds[0], bounds[4] - bounds[1], bounds[5] - bounds[2]))
        return max(farthest, 0) + max(diagonal * 0.01, 1e-3)
    }

    private static func sliding(_ section: ProjectRequestSection, by distance: Double) -> ProjectRequestSection {
        guard distance != 0 else { return section }
        let unit = simd_normalize(vector(section.normal))
        let origin = vector(section.origin) + unit * distance
        var moved = section
        moved.origin = [origin.x, origin.y, origin.z]
        return moved
    }

    private static func vector(_ values: [Double]) -> SIMD3<Double> {
        values.count == 3 ? SIMD3(values[0], values[1], values[2]) : .zero
    }
}

/// The view a demonstration starts from: the user's camera (with its orbit
/// center, radius and projection), section and pose. The first step eases
/// in from it; a missing camera cuts to the first step's.
struct ProjectDemonstrationEntry: Sendable {
    var camera: CameraRig? = nil
    var section: ProjectRequestSection? = nil
    var jointPositions: [String: Double] = [:]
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
    var hiddenPartIDs: [String]? = nil
    var ghostedPartIDs: [String]? = nil
    var highlight: [ProjectDemonstrationHighlightGroup]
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
    let demonstration: ProjectDemonstration
    /// Seconds into the timeline, within 0...duration.
    var time: Double
    var frame: ProjectDemonstrationFrame
    /// The frame in the displayed geometry's solids: hidden while visibility
    /// is scripted (nil otherwise), ghosted, and highlighted.
    var hiddenSolids: Set<Int>? = nil
    var ghostedSolids: Set<Int> = []
    var highlight = CADAgentHighlight()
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

    /// Whether the timeline has reached its end, holding the last frame.
    var isAtEnd: Bool { time >= demonstration.duration }

    /// The scripted camera the viewport shows, on its way back from the
    /// user's while it eases. Reduce Motion cuts to each step's camera
    /// instead of flying between them.
    func viewportCamera(reducingMotion: Bool) -> ProjectDemonstrationCamera? {
        var camera = frame.camera
        if reducingMotion, demonstration.steps.indices.contains(frame.step) { camera = demonstration.steps[frame.step].camera }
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
