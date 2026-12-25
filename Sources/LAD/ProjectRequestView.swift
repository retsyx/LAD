import Foundation
import simd

struct ProjectSelectionAnchor: Codable, Sendable, Equatable {
    var geometryType: String? = nil
    var position: [Double]? = nil
    var center: [Double]? = nil
    var normal: [Double]? = nil
    var axis: [Double]? = nil
    var direction: [Double]? = nil
    var startPoint: [Double]? = nil
    var endPoint: [Double]? = nil
    var radius: Double? = nil
    var majorRadius: Double? = nil
    var minorRadius: Double? = nil
    var length: Double? = nil
    var area: Double? = nil
    var volume: Double? = nil
    var bounds: [Double]? = nil
}

struct ProjectSelectedPart: Codable, Sendable, Equatable {
    /// Stable user-visible hierarchy identity; a solid-index fallback is used
    /// only when no named part metadata exists in the captured revision.
    var partID: String
    var name: String
    var path: [String]
    var solidIndex: Int
    var anchor: ProjectSelectionAnchor? = nil
}

struct ProjectSelectedFeature: Codable, Sendable, Equatable {
    var id: CADFeatureID
    var partID: String?
    var partName: String
    var partPath: [String]
    var anchor: ProjectSelectionAnchor? = nil
}

/// The section cut with the basis its hatch pattern follows.
struct ProjectRequestSection: Codable, Sendable, Equatable {
    var center: [Double]
    var origin: [Double]
    var normal: [Double]
    var horizontal: [Double]

    init(_ plane: CADSectionPlane) {
        center = [plane.center.x, plane.center.y, plane.center.z]
        origin = [plane.origin.x, plane.origin.y, plane.origin.z]
        normal = [plane.normal.x, plane.normal.y, plane.normal.z]
        horizontal = [plane.horizontal.x, plane.horizontal.y, plane.horizontal.z]
    }

    var plane: CADSectionPlane? {
        guard [center, origin, normal, horizontal].allSatisfy({ $0.count == 3 }) else { return nil }
        func vector(_ values: [Double]) -> SIMD3<Double> { SIMD3(values[0], values[1], values[2]) }
        return CADSectionPlane(center: vector(center), origin: vector(origin), normal: vector(normal),
                               horizontal: vector(horizontal))
    }
}

/// What the viewport showed: its size in points with the screen's pixels per
/// point, display, camera (CAD-world millimetres; yaw, elevation and roll in
/// radians) and section cut.
struct ProjectRequestViewport: Codable, Sendable, Equatable {
    var width: Double
    var height: Double
    var scale: Double
    var display: ViewportDisplayMode
    var grid: Bool
    var orthographic: Bool
    var target: [Double]
    var yaw: Double
    var elevation: Double
    var roll: Double
    var distance: Double
    var section: ProjectRequestSection? = nil

    var rig: CameraRig {
        var rig = CameraRig()
        rig.target = SIMD3(target[0], target[1], target[2])
        rig.yaw = yaw; rig.elevation = elevation; rig.roll = roll
        rig.distance = distance
        rig.usesOrthographicProjection = orthographic
        return rig
    }

    /// The image size that keeps this viewport's aspect ratio.
    var renderSize: (width: Int, height: Int) {
        CADAgentRenderer.renderSize(width: width * scale, height: height * scale)
    }
}

/// A demonstration on screen when a request was made. The request view's
/// camera, section, pose and hidden parts are the displayed ones; the agent
/// highlight, ghosted parts, dimensions and explode are kept here, apart from
/// the user's selection and pose.
struct ProjectRequestDemonstration: Codable, Sendable, Equatable {
    /// The assistant response whose demonstration was shown.
    var responseMessageID: UUID
    /// Which of the response's demonstrations: its ID, nil for the default one.
    var demonstrationID: String? = nil
    /// The displayed step, counted from zero.
    var step: Int
    var highlight: [ProjectDemonstrationHighlightGroup]? = nil
    var ghostedPartIDs: [String]? = nil
    var dimensions: [ProjectDemonstrationDimension]? = nil
    /// Display displacements by part ID, after the recorded pose.
    var explodeOffsets: [String: [Double]]? = nil
}

/// What the user saw and selected when making a request: the displayed
/// version, its 3D printing views, pose, hidden parts, viewport and the
/// selected parts and features. The version's program remains the source of
/// geometry; saved colors belong to the version.
struct ProjectRequestView: Codable, Sendable, Equatable, Identifiable {
    var id = UUID()
    /// The displayed version. Selected native indices and anchors belong to its geometry.
    var revisionID: UUID
    var capturedAt = Date()
    /// Whole-part selections, including explicitly selected folders' contents.
    /// Owning parts of selected subfeatures do not enter this collection.
    var parts: [ProjectSelectedPart] = []
    /// Preserves the user's feature-selection order, including mixed kinds.
    var features: [ProjectSelectedFeature] = []
    /// The displayed assembly pose by independent joint. Followers derive theirs.
    var jointPositions: [String: Double]? = nil
    /// The 3D printing version view: geometry, selection and section belong to
    /// the program's printing version in its built coordinates, regardless of
    /// joint positions.
    var printVersion: Bool? = nil
    /// The 3D printing layout view: parts oriented and packed on the build plate.
    var printLayout: Bool? = nil
    var hiddenSolids: [Int]? = nil
    var hiddenPartIDs: [String]? = nil
    /// Colors the open color editor previewed, by part ID.
    var colorOverrides: [String: PartColor]? = nil
    /// Nil when no viewport showed the design.
    var viewport: ProjectRequestViewport? = nil
    /// The demonstration shown when the request was made, if any.
    var demonstration: ProjectRequestDemonstration? = nil

    static let maximumParts = 8_192
    static let maximumFeatures = 8_192

    var hasSelection: Bool { !parts.isEmpty || !features.isEmpty }

    static func capture(revisionID: UUID, preview: PreviewMesh?, nodes: [PartNode],
                        selectedSolids: Set<Int>, selectedNodeIDs: Set<String>,
                        selectedFeatures: [CADFeatureID], assemblyPose: AssemblyPose? = nil,
                        jointPositions: [String: Double] = [:], printVersion: Bool = false, printLayout: Bool = false,
                        hiddenSolids: Set<Int> = [], hiddenPartIDs: Set<String> = [],
                        colorOverrides: [String: PartColor] = [:],
                        viewport: ProjectRequestViewport? = nil) -> ProjectRequestView {
        struct Owner {
            var id: String
            var name: String
            var path: [String]
        }
        var owners: [Int: Owner] = [:]
        var wholeParts = selectedSolids
        func visit(_ nodes: [PartNode], ancestors: [String]) {
            for node in nodes {
                let path = ancestors + [node.name]
                for index in node.solidIndices { owners[index] = Owner(id: node.id, name: node.name, path: path) }
                if selectedNodeIDs.contains(node.id) { wholeParts.formUnion(node.allSolidIndices) }
                visit(node.children ?? [], ancestors: path)
            }
        }
        visit(nodes, ancestors: [])
        // Saved hierarchy identities remain selectable while native geometry
        // is replaying. Preserve that part intent without inventing anchors or
        // starting a worker solely to capture the request.
        let solidCount = preview?.solids ?? ((owners.keys.filter { $0 >= 0 && $0 < 1_000_000 }.max() ?? -1) + 1)

        var seenFeatures = Set<CADFeatureID>()
        let orderedFeatures = selectedFeatures.filter {
            $0.solidIndex >= 0 && $0.solidIndex < solidCount && $0.localIndex >= 0 && seenFeatures.insert($0).inserted
        }
        let wanted = Set(orderedFeatures)
        let vertices = Dictionary(uniqueKeysWithValues: (preview?.topology?.vertices ?? [])
            .filter { wanted.contains($0.id) }.map { ($0.id, $0) })
        let edges = Dictionary(uniqueKeysWithValues: (preview?.topology?.edges ?? [])
            .filter { wanted.contains($0.id) }.map { ($0.id, $0) })
        let faces = Dictionary(uniqueKeysWithValues: (preview?.topology?.faces ?? [])
            .filter { wanted.contains($0.id) }.map { ($0.id, $0) })
        let partFacts = Dictionary(uniqueKeysWithValues: (preview?.topology?.parts ?? []).map { ($0.solidIndex, $0) })

        func owner(_ index: Int) -> Owner {
            owners[index] ?? Owner(id: "solid:\(index)", name: "Part \(index + 1)", path: ["Part \(index + 1)"])
        }
        func posed(_ anchor: ProjectSelectionAnchor?, solid: Int) -> ProjectSelectionAnchor? {
            guard var anchor, let matrix = assemblyPose?.solidTransforms[solid] else { return anchor }
            anchor.position = anchor.position.map { AssemblySolidTransform.point($0, by: matrix) }
            anchor.center = anchor.center.map { AssemblySolidTransform.point($0, by: matrix) }
            anchor.startPoint = anchor.startPoint.map { AssemblySolidTransform.point($0, by: matrix) }
            anchor.endPoint = anchor.endPoint.map { AssemblySolidTransform.point($0, by: matrix) }
            anchor.normal = anchor.normal.map { AssemblySolidTransform.point($0, by: matrix, direction: true) }
            anchor.axis = anchor.axis.map { AssemblySolidTransform.point($0, by: matrix, direction: true) }
            anchor.direction = anchor.direction.map { AssemblySolidTransform.point($0, by: matrix, direction: true) }
            // Rotating an old bounding box does not give exact CAD bounds.
            anchor.bounds = nil
            return anchor
        }
        let parts = wholeParts.filter { $0 >= 0 && $0 < solidCount }.sorted().map { index in
            let identity = owner(index)
            let anchor = partFacts[index].map { fact in
                ProjectSelectionAnchor(center: fact.centroid, area: fact.area, volume: fact.volume, bounds: fact.bounds)
            }
            return ProjectSelectedPart(partID: identity.id, name: identity.name, path: identity.path,
                                       solidIndex: index, anchor: posed(anchor, solid: index))
        }
        let features = orderedFeatures.compactMap { id -> ProjectSelectedFeature? in
            let anchor: ProjectSelectionAnchor
            switch id.kind {
            case .vertex:
                guard let vertex = vertices[id] else { return nil }
                anchor = ProjectSelectionAnchor(geometryType: "vertex", position: vertex.position)
            case .edge:
                guard let edge = edges[id] else { return nil }
                anchor = ProjectSelectionAnchor(geometryType: edge.type, center: edge.center, axis: edge.axis,
                    direction: edge.direction, startPoint: edge.startPoint, endPoint: edge.endPoint,
                    radius: edge.radius, majorRadius: edge.majorRadius, minorRadius: edge.minorRadius, length: edge.length)
            case .face:
                guard let face = faces[id] else { return nil }
                anchor = ProjectSelectionAnchor(geometryType: face.type, center: face.center, normal: face.normal,
                    axis: face.axis, radius: face.radius, majorRadius: face.majorRadius, minorRadius: face.minorRadius, area: face.area)
            }
            let identity = owner(id.solidIndex)
            return ProjectSelectedFeature(id: id, partID: owners[id.solidIndex]?.id, partName: identity.name,
                                          partPath: identity.path, anchor: posed(anchor, solid: id.solidIndex))
        }
        return ProjectRequestView(revisionID: revisionID, parts: parts, features: features,
                                  jointPositions: jointPositions.isEmpty ? nil : jointPositions,
                                  printVersion: printVersion ? true : nil, printLayout: printLayout ? true : nil,
                                  hiddenSolids: hiddenSolids.isEmpty ? nil : hiddenSolids.sorted(),
                                  hiddenPartIDs: hiddenPartIDs.isEmpty ? nil : hiddenPartIDs.sorted(),
                                  colorOverrides: colorOverrides.isEmpty ? nil : colorOverrides, viewport: viewport)
    }

    func validate() throws {
        if let positions = jointPositions {
            guard positions.count <= 8_192, positions.allSatisfy({
                !$0.key.isEmpty && $0.key.utf8.count <= 1_024 && $0.value.isFinite && abs($0.value) <= 1e9
            }) else { throw LADError.message("The saved request view has invalid assembly positions.") }
        }
        func invalid() -> LADError { .message("The saved request view is invalid.") }
        func text(_ value: String, maximum: Int = 1_024) -> Bool {
            !value.isEmpty && value.utf8.count <= maximum && !NameText.holdsRefusedCharacters(value)
        }
        func path(_ values: [String]) -> Bool {
            !values.isEmpty && values.count <= 64 && values.allSatisfy { text($0) }
        }
        func vector(_ values: [Double]?, count: Int = 3, within limit: Double = 1_000_000.1) -> Bool {
            values.map { $0.count == count && $0.allSatisfy { $0.isFinite && abs($0) <= limit } } ?? true
        }
        func nonnegative(_ value: Double?) -> Bool { value.map { $0.isFinite && $0 >= 0 } ?? true }
        func anchor(_ value: ProjectSelectionAnchor?) -> Bool {
            guard let value else { return true }
            return (value.geometryType.map { text($0, maximum: 64) } ?? true) &&
                [value.position, value.normal, value.axis, value.direction, value.startPoint, value.endPoint].allSatisfy { vector($0) } &&
                vector(value.center, within: CADMeasurements.sizeLimit) &&
                [value.radius, value.majorRadius, value.minorRadius, value.length, value.area, value.volume].allSatisfy(nonnegative) &&
                vector(value.bounds, count: 6) && (value.bounds.map { bounds in (0..<3).allSatisfy { bounds[$0] <= bounds[$0 + 3] } } ?? true)
        }
        func finite(_ value: Double, within limit: Double) -> Bool { value.isFinite && abs(value) <= limit }
        func direction(_ values: [Double]) -> Bool {
            vector(values) && values.count == 3 && simd_length(SIMD3(values[0], values[1], values[2])) > 1e-12
        }
        guard (hiddenSolids ?? []).count <= Self.maximumParts, Set(hiddenSolids ?? []).count == (hiddenSolids ?? []).count,
              (hiddenSolids ?? []).allSatisfy({ (0..<1_000_000).contains($0) }),
              (hiddenPartIDs ?? []).count <= Self.maximumParts, (hiddenPartIDs ?? []).allSatisfy({ text($0) }),
              (colorOverrides ?? [:]).count <= Self.maximumParts,
              (colorOverrides ?? [:]).allSatisfy({ text($0.key) && $0.value.isValid }) else { throw invalid() }
        if let viewport {
            guard [viewport.width, viewport.height].allSatisfy({ $0.isFinite && (1...100_000).contains($0) }),
                  viewport.scale.isFinite, (0.25...16).contains(viewport.scale),
                  viewport.target.count == 3, viewport.target.allSatisfy({ finite($0, within: 1e9) }),
                  [viewport.yaw, viewport.elevation, viewport.roll].allSatisfy({ finite($0, within: 1e6) }),
                  viewport.distance.isFinite, viewport.distance > 0, viewport.distance <= 1e9 else { throw invalid() }
            if let section = viewport.section {
                guard section.center.count == 3, section.origin.count == 3, vector(section.center), vector(section.origin),
                      direction(section.normal), direction(section.horizontal), section.plane != nil else { throw invalid() }
            }
        }
        if let demonstration {
            func target(_ part: ProjectSelectedPart) -> Bool {
                part.solidIndex >= 0 && part.solidIndex < 1_000_000 && text(part.partID) && text(part.name) && path(part.path) && anchor(part.anchor)
            }
            func target(_ feature: ProjectSelectedFeature) -> Bool {
                feature.id.solidIndex >= 0 && feature.id.solidIndex < 1_000_000 && feature.id.localIndex >= 0 &&
                    feature.id.localIndex < 1_000_000 && (feature.partID.map { text($0) } ?? true) && text(feature.partName) &&
                    path(feature.partPath) && anchor(feature.anchor)
            }
            let groups = demonstration.highlight ?? []
            func end(_ end: ProjectDemonstrationDimension.End) -> Bool {
                (end.part.map(target) ?? true) && (end.feature.map(target) ?? true) && (end.part == nil) != (end.feature == nil)
                    && vector(end.point)
            }
            let dimensions = demonstration.dimensions ?? []
            guard dimensions.count <= ProjectDemonstrationDimension.maximumPerStep,
                  dimensions.allSatisfy({ $0.value.isFinite && $0.value >= 0 && ($0.label.map { text($0, maximum: 256) } ?? true)
                      && end($0.from) && end($0.to) }),
                  (demonstration.explodeOffsets ?? [:]).count <= Self.maximumParts,
                  (demonstration.explodeOffsets ?? [:]).allSatisfy({ text($0.key) && vector($0.value) }) else { throw invalid() }
            guard (0..<ProjectDemonstration.maximumSteps).contains(demonstration.step),
                  demonstration.demonstrationID.map(ProjectDemonstration.isValidID) ?? true,
                  groups.count <= Self.maximumParts,
                  groups.reduce(0, { $0 + $1.parts.count + $1.features.count }) <= Self.maximumParts + Self.maximumFeatures,
                  groups.allSatisfy({ group in
                      (group.label.map { text($0, maximum: 256) } ?? true) &&
                          group.parts.allSatisfy(target) && group.features.allSatisfy(target)
                  }),
                  (demonstration.ghostedPartIDs ?? []).count <= Self.maximumParts,
                  (demonstration.ghostedPartIDs ?? []).allSatisfy({ text($0) }) else { throw invalid() }
        }
        guard capturedAt.timeIntervalSinceReferenceDate.isFinite,
              parts.count <= Self.maximumParts, features.count <= Self.maximumFeatures,
              Set(parts.map(\.solidIndex)).count == parts.count,
              Set(features.map(\.id)).count == features.count,
              parts.allSatisfy({ $0.solidIndex >= 0 && $0.solidIndex < 1_000_000 && text($0.partID) && text($0.name) && path($0.path) && anchor($0.anchor) }),
              features.allSatisfy({ $0.id.solidIndex >= 0 && $0.id.solidIndex < 1_000_000 &&
                  $0.id.localIndex >= 0 && $0.id.localIndex < 1_000_000 &&
                  ($0.partID.map { text($0) } ?? true) && text($0.partName) && path($0.partPath) && anchor($0.anchor) }) else { throw invalid() }
    }
}
