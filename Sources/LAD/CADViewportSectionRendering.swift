import AppKit
import SceneKit
import simd

@MainActor
enum CADViewportSectionRendering {
    private static let planeKey = "cadSectionPlane"
    private static let hatchAxisKey = "cadSectionHatchAxis"
    private static let clipping = """
    #pragma arguments
    float4 cadSectionPlane;
    #pragma body
    float4 cadWorldPosition = scn_frame.inverseViewTransform * float4(_surface.position, 1.0);
    // A face that seeds the cut lies on its boundary. Allow roundoff from
    // reconstructing the world position as well as from the plane equation.
    float3 cadScale = abs(cadWorldPosition.xyz) + abs(_surface.position);
    float cadMagnitude = max(max(cadScale.x, cadScale.y), max(cadScale.z, abs(cadSectionPlane.w)));
    if (dot(cadSectionPlane, cadWorldPosition) > \(CADSectionPlane.renderRoundoff) * max(1.0, cadMagnitude)) {
        discard_fragment();
    }
    """

    private static let hatchPattern = """
    #pragma arguments
    float4 cadSectionHatchAxis;
    #pragma body
    float4 cadWorldPosition = scn_frame.inverseViewTransform * float4(_surface.position, 1.0);
    float cadBand = dot(cadSectionHatchAxis, cadWorldPosition);
    float cadPhase = abs(fract(cadBand) - 0.5);
    float cadFeather = max(fwidth(cadBand), 0.01);
    float cadHatch = 1.0 - smoothstep(0.067, 0.067 + cadFeather, cadPhase);

    """
    private static let hatching = hatchPattern
        + "_output.color.rgb *= 1.0 - 0.50 * cadHatch * (1.0 - smoothstep(0.1, 0.6, cadFeather));"
    private static let hatchLines = hatchPattern
        + "if (cadHatch < 0.5 && cadFeather < 0.6) { discard_fragment(); }"

    static func apply(_ plane: CADSectionPlane?, to material: SCNMaterial) {
        var modifiers = material.shaderModifiers ?? [:]
        if let plane {
            if modifiers[.surface] != clipping {
                modifiers[.surface] = clipping
                material.shaderModifiers = modifiers
            }
            bind(plane.equation, to: material, key: planeKey)
        } else if modifiers[.surface] == clipping {
            modifiers.removeValue(forKey: .surface)
            material.shaderModifiers = modifiers.isEmpty ? nil : modifiers
        }
    }

    /// Brings overlaps in front of the caps they lie on. Two triangulations of
    /// one plane differ in depth by the rounding of their corners, 1/256 of a
    /// pixel, times the plane's slope. Half a pixel exceeds that until the cut
    /// is all but edge-on. Moving along the view ray keeps the drawn position.
    private static let lifting = """
    #pragma body
    float4 cadView = scn_node.modelViewTransform * _geometry.position;
    bool cadParallel = scn_frame.projectionTransform[3][3] > 0.5;
    float cadPixel = 2.0 * (cadParallel ? 1.0 : abs(cadView.z)) * scn_frame.inverseResolution.y
        / max(abs(scn_frame.projectionTransform[1][1]), 1e-8);
    float cadLift = 0.5 * cadPixel + 2e-6 * abs(cadView.z);
    if (cadParallel) {
        cadView.z += cadLift;
    } else {
        cadView.xyz *= 1.0 - cadLift / max(abs(cadView.z), 1e-8);
    }
    _geometry.position = scn_node.inverseModelViewTransform * cadView;
    """

    static func hatch(_ material: SCNMaterial, linesOnly: Bool = false, lifted: Bool = false) {
        material.shaderModifiers = [.fragment: linesOnly ? hatchLines : hatching]
        if lifted { material.shaderModifiers?[.geometry] = lifting }
    }

    static func setHatchAxis(_ axis: SIMD4<Float>, on material: SCNMaterial) {
        let fragment = material.shaderModifiers?[.fragment]
        guard fragment == hatching || fragment == hatchLines else { return }
        bind(axis, to: material, key: hatchAxisKey)
    }

    static func copyParameters(from source: SCNMaterial, to destination: SCNMaterial) {
        let modifiers = source.shaderModifiers
        if modifiers?[.surface] == clipping, let value = source.value(forKey: planeKey) {
            destination.setValue(value, forKey: planeKey)
        }
        let fragment = modifiers?[.fragment]
        if fragment == hatching || fragment == hatchLines, let value = source.value(forKey: hatchAxisKey) {
            destination.setValue(value, forKey: hatchAxisKey)
        }
    }

    private static func bind(_ value: SIMD4<Float>, to material: SCNMaterial, key: String) {
        material.setValue(NSValue(scnVector4: SCNVector4(value.x, value.y, value.z, value.w)), forKey: key)
    }
}

/// Visual section caps use the same display triangles as the clipped scene.
/// Preparation keeps one cut in flight and coalesces later edits to the most
/// recent request. The caller installs its plane and cap in the same scene update.
///
/// Releasing a cap's materials while the render thread draws let SceneKit
/// draw the next cap's new materials with stale state for a frame, so moving
/// caps flickered. Every cap therefore shares these materials: a cap supplies
/// only geometry, and its hatch axis is bound when it is shown.
@MainActor
final class CADViewportSectionCaps {
    /// What one cut shows.
    @MainActor
    final class Cap {
        /// Nil where the cut passes through no material.
        let geometry: SCNGeometry?
        /// Whether every overlap of parts in the cut is hatched. Otherwise
        /// parts that look clear may overlap.
        let marksOverlaps: Bool
        fileprivate let depth: SCNGeometry?
        fileprivate let hatchAxis: SIMD4<Float>

        fileprivate init(geometry: SCNGeometry?, depth: SCNGeometry?, hatchAxis: SIMD4<Float>, marksOverlaps: Bool) {
            self.geometry = geometry
            self.depth = depth
            self.hatchAxis = hatchAxis
            self.marksOverlaps = marksOverlaps
        }
    }

    private struct MaterialKey: Hashable {
        let interference: Bool
        let wire: Bool
    }

    private struct Request {
        let plane: CADSectionPlane
        let mesh: CADViewportPreparedMesh
        let transforms: [Int: simd_double4x4]
        let hidden: Set<Int>
        let partOwners: [Int: Int]
        let wire: Bool
        let renderer: SCNRenderer?
        let present: @MainActor (CADSectionPlane?, Cap?) -> Void
    }

    let node = SCNNode()
    /// A depth-only copy of the cap, which occludes partially opaque parts
    /// behind it in shaded and edge displays.
    private let depthNode = SCNNode()
    private let depthMaterial = SCNMaterial()
    private var capMaterials: [MaterialKey: SCNMaterial] = [:]
    private(set) var shown: Cap?
    /// How far the depth copy sits behind the cap; see `CADTranslucency.depthRecess`.
    var depthRecess: Float = 0.01 {
        didSet {
            guard depthRecess != oldValue else { return }
            CADTranslucency.recess(depthMaterial, by: depthRecess)
        }
    }
    private var task: Task<Void, Never>?
    private var pending: Request?
    var isPreparing: Bool { task != nil }

    init() {
        node.categoryBitMask = CADViewportCategory.sectionCaps
        depthNode.categoryBitMask = CADViewportCategory.opaqueVisibility
        depthNode.renderingOrder = CADTranslucency.opaqueDepthRenderingOrder
        node.addChildNode(depthNode)
        depthMaterial.lightingModel = .constant
        depthMaterial.colorBufferWriteMask = []
        depthMaterial.isDoubleSided = true
        depthMaterial.writesToDepthBuffer = true
        depthMaterial.readsFromDepthBuffer = true
        CADTranslucency.recess(depthMaterial, by: depthRecess)
    }

    func show(_ cap: Cap?) {
        shown = cap
        if let cap {
            for material in cap.geometry?.materials ?? [] { CADViewportSectionRendering.setHatchAxis(cap.hatchAxis, on: material) }
        }
        node.geometry = cap?.geometry
        depthNode.geometry = cap?.depth
    }

    deinit { task?.cancel() }

    func update(plane: CADSectionPlane?, mesh: CADViewportPreparedMesh?, transforms: [Int: simd_double4x4],
                hidden: Set<Int>, partOwners: [Int: Int] = [:], mode: ViewportDisplayMode, renderer: SCNRenderer?,
                replacingInputs: Bool = false,
                present: @escaping @MainActor (CADSectionPlane?, Cap?) -> Void) {
        if replacingInputs || plane == nil || mesh == nil {
            task?.cancel()
            task = nil
            pending = nil
        }
        guard let plane, let mesh else { present(nil, nil); return }
        pending = Request(plane: plane, mesh: mesh, transforms: transforms, hidden: hidden, partOwners: partOwners,
                          wire: mode == .wireframe, renderer: renderer, present: present)
        startNext()
        if replacingInputs { present(nil, nil) }
    }

    private func startNext() {
        guard task == nil, let request = pending else { return }
        pending = nil
        let worker = Task.detached(priority: .userInitiated) { [mesh = request.mesh, plane = request.plane,
                transforms = request.transforms, hidden = request.hidden, partOwners = request.partOwners, wire = request.wire] in
            try CADSectionCapMesh(mesh: mesh, plane: plane, transforms: transforms, hidden: hidden, partOwners: partOwners, wire: wire)
        }
        task = Task { [weak self] in
            let result = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            let geometry = result.flatMap { $0.vertexCount == 0 ? nil : self?.geometry($0, wire: request.wire) }
            let depth = geometry.flatMap { self?.depthCopy(of: $0) }
            var ready = result != nil
            if let geometry, let renderer = request.renderer {
                ready = await withCheckedContinuation { continuation in
                    renderer.prepare([geometry] + (depth.map { [$0] } ?? [])) { continuation.resume(returning: $0) }
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.startNext()
            request.present(request.plane, Cap(geometry: ready ? geometry : nil, depth: ready ? depth : nil,
                                               hatchAxis: result?.hatchAxis ?? .zero,
                                               marksOverlaps: ready && result?.marksOverlaps == true))
        }
    }

    /// Filled caps share their buffers with a copy that writes depth only.
    private func depthCopy(of cap: SCNGeometry) -> SCNGeometry? {
        let elements = cap.elements.filter { $0.primitiveType == .triangles }
        guard !elements.isEmpty else { return nil }
        let copy = SCNGeometry(sources: cap.sources, elements: elements)
        copy.materials = [depthMaterial]
        return copy
    }

    /// Wire caps outline the cut without hatching or depth; interference is
    /// always filled and hatched.
    private func material(interference: Bool, wire: Bool) -> SCNMaterial {
        let key = MaterialKey(interference: interference, wire: wire)
        if let material = capMaterials[key] { return material }
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = interference
            ? NSColor(srgbRed: 0.92, green: 0.22, blue: 0.23, alpha: 1)
            : NSColor(srgbRed: 0.59, green: 0.61, blue: 0.64, alpha: 1)
        material.isDoubleSided = true
        material.readsFromDepthBuffer = !wire
        material.writesToDepthBuffer = !wire
        if interference || !wire { CADViewportSectionRendering.hatch(material, linesOnly: wire, lifted: interference && !wire) }
        capMaterials[key] = material
        return material
    }

    private func geometry(_ cap: CADSectionCapMesh, wire: Bool) -> SCNGeometry {
        let vertices = SCNGeometrySource(data: cap.vertices, semantic: .vertex, vectorCount: cap.vertexCount,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                        dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        func element(_ indices: Data, lines: Bool) -> SCNGeometryElement {
            SCNGeometryElement(data: indices, primitiveType: lines ? .line : .triangles,
                               primitiveCount: indices.count / MemoryLayout<UInt32>.size / (lines ? 2 : 3),
                               bytesPerIndex: MemoryLayout<UInt32>.size)
        }
        var elements = [SCNGeometryElement]()
        var materials = [SCNMaterial]()
        if !cap.materialIndices.isEmpty {
            elements.append(element(cap.materialIndices, lines: wire))
            materials.append(material(interference: false, wire: wire))
        }
        if !cap.overlapIndices.isEmpty {
            elements.append(element(cap.overlapIndices, lines: false))
            materials.append(material(interference: true, wire: wire))
        }
        let geometry = SCNGeometry(sources: [vertices], elements: elements)
        geometry.materials = materials
        return geometry
    }
}

struct CADSectionCapMesh: Sendable {
    /// Drawing buffers, complete before they reach the main actor.
    private(set) var vertices = Data()
    /// Triangles of the cut through the parts, or its outlines as lines.
    private(set) var materialIndices = Data()
    /// Triangles where parts overlap, which lie on those of the parts.
    private(set) var overlapIndices = Data()
    /// Whether every overlap in the cut was found.
    private(set) var marksOverlaps = false
    let hatchAxis: SIMD4<Float>
    var vertexCount: Int { vertices.count / MemoryLayout<SIMD3<Float>>.stride }

    /// Bounds the work and memory of one cut. A mesh of a million triangles,
    /// the most LAD displays, stays within it unless edges cross without end,
    /// as in fine gratings across each other.
    private static let limit = CADSectionSweep.Limit(visits: 200_000_000, trapezoids: 600_000)

    private struct Contours: CADSectionFill {
        private var inside = false
        /// An incomplete contour (for example an open synthetic preview)
        /// should never close over a cavity by guessing.
        func covers(edges count: Int) -> Bool { count.isMultiple(of: 2) }
        mutating func begin() { inside = false }
        mutating func cross(_ edge: CADSectionSweep.Edge) -> Bool {
            inside.toggle()
            return inside
        }
    }

    init(mesh: CADViewportPreparedMesh, plane: CADSectionPlane,
         transforms: [Int: simd_double4x4], hidden: Set<Int>, partOwners: [Int: Int], wire: Bool) throws {
        let span = Self.span(mesh.mesh.bounds)
        let spacing = max(span / 55, 1e-7)
        let axis = (plane.horizontal + plane.vertical) / spacing
        // The fixed center keeps the pattern in place while the hub moves.
        hatchAxis = SIMD4(SIMD3<Float>(axis), Float(-simd_dot(axis, plane.center)))
        let coordinateTolerance = max(1e-12, span * 1e-10)
        func snap(_ value: Double) -> Double {
            (value / coordinateTolerance).rounded() * coordinateTolerance
        }
        let worldPlane = SIMD4(plane.normal, -simd_dot(plane.normal, plane.origin))
        let basis = Basis(plane: plane, bounds: mesh.mesh.bounds)
        // Outlines have two corners for each line, areas four.
        var corners = [SIMD3<Float>]()
        let worldHorizontal = SIMD4(basis.horizontal, -simd_dot(basis.horizontal, basis.origin))
        let worldVertical = SIMD4(basis.vertical, -simd_dot(basis.vertical, basis.origin))

        let sections = mesh.groups.sorted { $0.key < $1.key }.compactMap { solid, indices
            -> (solid: Int, indices: [Int32], transform: simd_double4x4, plane: SIMD4<Double>)? in
            guard !hidden.contains(solid) else { return nil }
            let transform = simd_transpose(transforms[solid] ?? matrix_identity_double4x4)
            let localPlane = transform * worldPlane
            if let bounds = mesh.solidBounds[solid], !Self.intersects(bounds, plane: localPlane) { return nil }
            return (solid, indices, transform, localPlane)
        }
        let findsOverlaps = Set(sections.map { partOwners[$0.solid] ?? $0.solid }).count > 1
        // By solid, so that nearly touching ones can take their exact outlines.
        var material = [(owner: Int, areas: [CADSectionSweep.Trapezoid])]()
        var outlines = CADSectionOutlines(mesh: mesh.mesh)
        var isComplete = true
        var limit = Self.limit

        for (solid, indices, transform, localPlane) in sections {
            try Task.checkCancellation()
            let horizontal = transform * worldHorizontal
            let vertical = transform * worldVertical
            func project(_ p: SIMD4<Double>) -> SIMD2<Double> {
                SIMD2(snap(simd_dot(horizontal, p)), snap(simd_dot(vertical, p)))
            }
            func vertex(_ i: Int) -> SIMD4<Double> {
                SIMD4(SIMD3<Double>(mesh.mesh.position(Int(indices[i]))), 1)
            }
            // A face in the plane bounds the cap rather than capping itself.
            func distance(_ p: SIMD4<Double>) -> Double {
                CADSectionPlane.renderedDistance(of: p, from: localPlane)
            }
            func crossing(_ a: SIMD4<Double>, _ da: Double, _ b: SIMD4<Double>, _ db: Double) -> SIMD2<Double>? {
                // Always interpolate in retained-to-removed order so the
                // shared edge of adjacent triangles rounds identically.
                if da <= 0, db > 0 { return project(a + da / (da - db) * (b - a)) }
                if db <= 0, da > 0 { return project(b + db / (db - da) * (a - b)) }
                return nil
            }
            var segments = [CADSectionOutlines.Segment]()
            var retained = false
            for index in stride(from: 0, to: indices.count, by: 3) {
                if index.isMultiple(of: 768) { try Task.checkCancellation() }
                let a = vertex(index), b = vertex(index + 1), c = vertex(index + 2)
                let da = distance(a), db = distance(b), dc = distance(c)
                retained = retained || min(da, db, dc) < 0
                guard min(da, db, dc) <= 0, max(da, db, dc) > 0 else { continue }
                if let start = crossing(a, da, b, db) {
                    guard let end = crossing(b, db, c, dc) ?? crossing(c, dc, a, da), start != end else { continue }
                    segments.append(.init(start: start, end: end, triangle: index))
                } else if let start = crossing(b, db, c, dc), let end = crossing(c, dc, a, da), start != end {
                    segments.append(.init(start: start, end: end, triangle: index))
                }
            }
            guard retained else { continue }

            if wire {
                for (index, segment) in segments.enumerated() {
                    if index.isMultiple(of: 768) { try Task.checkCancellation() }
                    corners.append(basis.world(segment.start))
                    corners.append(basis.world(segment.end))
                }
                if !findsOverlaps || !isComplete { continue }
            }
            var edges = [CADSectionSweep.Edge]()
            edges.reserveCapacity(segments.count)
            for segment in segments where segment.start.y != segment.end.y {
                edges.append(segment.start.y < segment.end.y ? .init(start: segment.start, end: segment.end)
                             : .init(start: segment.end, end: segment.start))
            }
            var contours = Contours()
            guard let areas = try CADSectionSweep.trapezoids(between: edges, filling: &contours, tolerance: coordinateTolerance,
                                                             limit: &limit) else {
                isComplete = false
                continue
            }
            if !wire { for area in areas { corners.append(contentsOf: basis.corners(of: area)) } }
            if findsOverlaps {
                let owner = partOwners[solid] ?? solid
                if let normals = mesh.mesh.vertexNormals {
                    try outlines.add(segments, at: material.count, owner: owner,
                                     from: .init(positions: mesh.mesh.positions, normals: normals, indices: indices, faces: mesh.faceIDsBySolid[solid] ?? [],
                                                 plane: localPlane, horizontal: horizontal, vertical: vertical))
                }
                material.append((owner, areas))
            }
        }
        let count = corners.count
        materialIndices = wire ? Self.data(Array(0..<UInt32(count))) : Self.quads(0..<count)
        if isComplete, findsOverlaps {
            isComplete = try outlines.divideAlike(limit: &limit)
            for (place, edges) in outlines.nearlyTouching() where isComplete {
                var fill = CADSectionOutlines.Fill()
                if let areas = try CADSectionSweep.trapezoids(between: edges, filling: &fill, tolerance: coordinateTolerance, limit: &limit) {
                    material[place].areas = areas
                } else {
                    isComplete = false
                }
            }
        }
        if isComplete, findsOverlaps {
            let owned = material.flatMap { owner, areas in areas.map { CADSectionInterference.Material(owner: owner, area: $0) } }
            if let overlaps = try CADSectionInterference.overlaps(in: owned, tolerance: coordinateTolerance, limit: Self.limit) {
                for area in overlaps { corners.append(contentsOf: basis.corners(of: area)) }
                overlapIndices = Self.quads(count..<corners.count)
            } else {
                isComplete = false
            }
        }
        marksOverlaps = isComplete
        vertices = Self.data(corners)
    }

    private static func data<T>(_ values: [T]) -> Data { values.withUnsafeBufferPointer { Data(buffer: $0) } }

    private static func quads(_ corners: Range<Int>) -> Data {
        var indices = [UInt32]()
        indices.reserveCapacity(corners.count / 4 * 6)
        for corner in stride(from: UInt32(corners.lowerBound), to: UInt32(corners.upperBound), by: 4) {
            for offset: UInt32 in [0, 1, 2, 0, 2, 3] { indices.append(corner + offset) }
        }
        return data(indices)
    }

    /// Coordinates in the cut that follow from the cut alone. The plane's own
    /// can follow the camera that placed it, and what is found and drawn must not.
    private struct Basis {
        let origin, horizontal, vertical: SIMD3<Double>

        init(plane: CADSectionPlane, bounds: [Double]) {
            // Near the geometry, to preserve precision.
            let center = bounds.count == 6 ? SIMD3(bounds[0] + bounds[3], bounds[1] + bounds[4], bounds[2] + bounds[5]) / 2 : plane.origin
            origin = center - plane.normal * simd_dot(plane.normal, center - plane.origin)
            let size = abs(plane.normal)
            let up = size.z <= size.x && size.z <= size.y ? SIMD3(0.0, 0, 1) : size.y <= size.x ? SIMD3(0.0, 1, 0) : SIMD3(1.0, 0, 0)
            horizontal = simd_normalize(simd_cross(up, plane.normal))
            vertical = simd_cross(plane.normal, horizontal)
        }

        func world(_ uv: SIMD2<Double>) -> SIMD3<Float> {
            SIMD3<Float>(origin + uv.x * horizontal + uv.y * vertical)
        }

        func corners(of area: CADSectionSweep.Trapezoid) -> [SIMD3<Float>] {
            [world(area.bottomLeft), world(area.bottomRight), world(area.topRight), world(area.topLeft)]
        }
    }

    private static func span(_ bounds: [Double]) -> Double {
        guard bounds.count == 6 else { return 1 }
        return simd_length(SIMD3(bounds[3] - bounds[0], bounds[4] - bounds[1], bounds[5] - bounds[2]))
    }

    private static func intersects(_ bounds: [Double], plane: SIMD4<Double>) -> Bool {
        var minimum = plane.w
        var maximum = plane.w
        for axis in 0..<3 {
            let low = plane[axis] * bounds[axis], high = plane[axis] * bounds[axis + 3]
            minimum += min(low, high)
            maximum += max(low, high)
        }
        return minimum < 0 && maximum > 0
    }
}
