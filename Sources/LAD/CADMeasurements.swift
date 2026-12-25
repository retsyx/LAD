import Foundation

enum CADFeatureKind: String, Codable, CaseIterable, Sendable {
    case vertex, edge, face

    var title: String { rawValue.capitalized }
}

/// Session-local topology identity. Indices use the same native solid and
/// subshape ordering for picking, measurements, and selected STEP export.
struct CADFeatureID: Codable, Hashable, Sendable, Identifiable {
    var kind: CADFeatureKind
    var solidIndex: Int
    var localIndex: Int
    var id: String { "\(kind.rawValue):\(solidIndex):\(localIndex)" }
}

struct CADVertex: Codable, Sendable, Identifiable {
    var id: CADFeatureID
    var position: [Double]
    /// Bounds only seams, such as a sphere's pole; neither drawn nor picked.
    var seam: Bool? = nil
}

struct CADEdge: Codable, Sendable, Identifiable {
    var id: CADFeatureID
    var type: String
    var length: Double
    var polyline: [[Double]]
    var radius: Double? = nil
    var diameter: Double? = nil
    var center: [Double]? = nil
    var axis: [Double]? = nil
    /// A unit direction exists for straight edges only.
    var direction: [Double]? = nil
    var majorRadius: Double? = nil
    var minorRadius: Double? = nil
    var startPoint: [Double]? = nil
    var endPoint: [Double]? = nil
    /// A point inside a curve, which tells the two halves of a split circle
    /// apart. Straight edges have none.
    var middle: [Double]? = nil
    var sweepDegrees: Double? = nil
    var closed: Bool? = nil
    /// Joins the parametric sides of one smooth periodic or closed face. A
    /// seam keeps its identity and measurements without a display polyline.
    var seam: Bool? = nil
}

struct CADFace: Codable, Sendable, Identifiable {
    var id: CADFeatureID
    var type: String
    var area: Double
    /// Exact surface-area centroid, rather than the bounding-box midpoint.
    var center: [Double]
    /// Constant, oriented plane normal. Curved surfaces have no single normal.
    var normal: [Double]? = nil
    var axis: [Double]? = nil
    var radius: Double? = nil
    var majorRadius: Double? = nil
    var minorRadius: Double? = nil
    /// Length of the edges around the face, without hidden seams. A face without
    /// any, such as a whole sphere, has none.
    var perimeter: Double? = nil
    var diameter: Double? = nil
    var semiAngleDegrees: Double? = nil
}

struct CADPart: Codable, Sendable {
    var solidIndex: Int
    var area: Double
    var volume: Double
    var bounds: [Double]
    var centroid: [Double]
}

/// Derived session data only. Project archives retain programs and input
/// assets, never this topology metadata or the tessellation it accompanies.
struct CADTopology: Codable, Sendable {
    var vertices: [CADVertex]
    var edges: [CADEdge]
    var faces: [CADFace]
    var parts: [CADPart]

    func vertex(for id: CADFeatureID) -> CADVertex? { vertices.feature(id) }
    func edge(for id: CADFeatureID) -> CADEdge? { edges.feature(id) }
    func face(for id: CADFeatureID) -> CADFace? { faces.feature(id) }
    func contains(_ id: CADFeatureID) -> Bool {
        switch id.kind {
        case .vertex: return vertex(for: id) != nil
        case .edge: return edge(for: id) != nil
        case .face: return face(for: id) != nil
        }
    }
}

private extension Array where Element: Identifiable, Element.ID == CADFeatureID {
    /// A build lists its features by part and index, so one is found without
    /// going through those of a dense design. Features measured in a pose come
    /// in the order of the request.
    func feature(_ id: CADFeatureID) -> Element? {
        var low = startIndex, high = endIndex
        while low < high {
            let middle = (low + high) / 2, other = self[middle].id
            if (other.solidIndex, other.localIndex) < (id.solidIndex, id.localIndex) { low = middle + 1 } else { high = middle }
        }
        return low < endIndex && self[low].id == id ? self[low] : first { $0.id == id }
    }
}

enum CADMeasurementUnit: String, Codable, Sendable {
    case length = "mm"
    case area = "mm²"
    case volume = "mm³"
    case mass = "g"
    case angle = "°"
    case scalar = ""
}

struct CADMeasurementMetric: Codable, Sendable, Identifiable {
    var id: String
    var label: String
    var values: [Double]
    var unit: CADMeasurementUnit

    var formattedValue: String {
        formatValues { value in
            (abs(value) < 0.0000005 ? 0 : value).formatted(.number.precision(.fractionLength(0...6)))
        }
    }

    var displayValue: String {
        formatValues { value in
            (abs(value) <= 0.005 ? 0 : value).formatted(.number.precision(.fractionLength(0...2)))
        }
    }

    var fullPrecisionValue: String {
        formatValues { $0 == 0 ? "0" : String($0) }
    }

    private func formatValues(_ format: (Double) -> String) -> String {
        let number = values.map(format).joined(separator: ", ")
        return number + (unit == .scalar ? "" : unit == .angle ? unit.rawValue : " " + unit.rawValue)
    }
}

struct CADMeasurementReport: Codable, Sendable {
    var title: String
    var metrics: [CADMeasurementMetric]
    var features: [CADFeatureID]
    var solidIndices: [Int]
    var closestPoints: [[Double]]? = nil
    /// The vertex, edge or face each closest point lies on, where known.
    var closestFeatures: [CADFeatureID?]? = nil
}

enum CADMeasurements {
    /// The largest length, area or volume accepted from a build. It is far
    /// beyond anything the coordinate limit has room for, while sums and
    /// products of such values stay finite.
    static let sizeLimit = 1e24

    /// Whether every number describing the geometry can safely be calculated
    /// with. Finite alone is not enough: huge numbers overflow once combined.
    static func validGeometry(_ topology: CADTopology, coordinateLimit: Double) -> Bool {
        func coordinates(_ values: [Double]) -> Bool { values.allSatisfy { abs($0) <= coordinateLimit } }
        func point(_ values: [Double]) -> Bool { values.count == 3 && coordinates(values) }
        func optionalPoint(_ values: [Double]?) -> Bool { values.map(point) ?? true }
        // The center of an almost flat arc is far from the design.
        func center(_ values: [Double]) -> Bool { values.count == 3 && values.allSatisfy { abs($0) <= sizeLimit } }
        func size(_ value: Double) -> Bool { value >= 0 && value <= sizeLimit }
        func positive(_ value: Double) -> Bool { value > 0 && value <= sizeLimit }
        func optionalPositive(_ value: Double?) -> Bool { value.map(positive) ?? true }
        return topology.vertices.allSatisfy({ point($0.position) }) &&
            topology.edges.allSatisfy({ edge in
                size(edge.length) && edge.polyline.allSatisfy(point) && optionalPositive(edge.radius) && optionalPositive(edge.diameter) &&
                optionalPositive(edge.majorRadius) && optionalPositive(edge.minorRadius) && (edge.center.map(center) ?? true) && optionalPoint(edge.axis) &&
                optionalPoint(edge.direction) && optionalPoint(edge.startPoint) && optionalPoint(edge.endPoint) &&
                optionalPoint(edge.middle) &&
                (edge.sweepDegrees.map { $0 >= 0 && $0 <= 360.0001 } ?? true)
            }) &&
            topology.faces.allSatisfy({ face in
                positive(face.area) && point(face.center) &&
                optionalPoint(face.normal) && optionalPoint(face.axis) && optionalPositive(face.radius) && optionalPositive(face.diameter) &&
                optionalPositive(face.majorRadius) && optionalPositive(face.minorRadius) &&
                (face.perimeter.map(size) ?? true) && (face.semiAngleDegrees.map { $0 >= 0 && $0 <= 90 } ?? true)
            }) &&
            topology.parts.allSatisfy({ part in
                positive(part.area) && positive(part.volume) && part.bounds.count == 6 && coordinates(part.bounds) &&
                (0..<3).allSatisfy({ part.bounds[$0] <= part.bounds[$0 + 3] }) && point(part.centroid)
            })
    }

    /// Validate the app/worker contract before any picking code indexes these
    /// arrays. Complete topology ownership is required when metadata is present.
    static func validateTopology(_ preview: PreviewMesh) throws {
        guard let topology = preview.topology else {
            guard preview.triangleFaces == nil, preview.edgeFeatures == nil else {
                throw LADError.message("The CAD preview is missing its topology metadata.")
            }
            return
        }
        // Curved edge polygons share the surface mesher's boundary nodes.
        // Bound their total by the existing preview segment budget instead of
        // truncating individual curves and moving their chords into the solid.
        var remainingEdgeSegments = 250_000
        func polyline(_ points: [[Double]]) -> Bool {
            let segments = max(0, points.count - 1)
            guard segments <= remainingEdgeSegments else { return false }
            remainingEdgeSegments -= segments
            return true
        }
        func identities(_ ids: [CADFeatureID], kind: CADFeatureKind) -> Bool {
            var next: [Int: Int] = [:]
            for id in ids {
                guard id.kind == kind, id.solidIndex >= 0, id.solidIndex < preview.solids,
                      id.localIndex == next[id.solidIndex, default: 0] else { return false }
                next[id.solidIndex, default: 0] += 1
            }
            return true
        }
        // A faceted input can have one native face per display triangle.
        // Keep its metadata within the same budget as the preview mesh.
        guard topology.vertices.count <= 1_000_000, topology.edges.count <= 250_000, topology.faces.count <= 1_000_000,
              identities(topology.vertices.map(\.id), kind: .vertex), identities(topology.edges.map(\.id), kind: .edge),
              identities(topology.faces.map(\.id), kind: .face),
              topology.edges.allSatisfy({ !$0.type.isEmpty && $0.type.count <= 32 && polyline($0.polyline) }),
              topology.faces.allSatisfy({ !$0.type.isEmpty && $0.type.count <= 32 }),
              validGeometry(topology, coordinateLimit: 1_000_000.1),
              topology.parts.count == preview.solids, Set(topology.parts.map(\.solidIndex)) == Set(0..<preview.solids),
              let faces = preview.triangleFaces, faces.count == preview.triangleCount,
              faces.allSatisfy({ topology.faces.indices.contains($0) }),
              let edges = preview.edgeFeatures, edges.count == preview.edgeSegmentCount,
              edges.allSatisfy({ topology.edges.indices.contains($0) }) else {
            throw LADError.message("The CAD preview contains invalid topology metadata.")
        }
        if let owners = preview.triangleSolids {
            guard zip(faces, owners).allSatisfy({ topology.faces[$0.0].id.solidIndex == $0.1 }) else {
                throw LADError.message("The CAD preview face ownership does not match its parts.")
            }
        }
        if let owners = preview.edgeSolids {
            guard zip(edges, owners).allSatisfy({ topology.edges[$0.0].id.solidIndex == $0.1 }) else {
                throw LADError.message("The CAD preview edge ownership does not match its parts.")
            }
        }
    }

    /// Single-item and aggregate metrics of distinct features already come from
    /// exact native geometry. Computing these locally avoids a Python startup
    /// for each pick.
    static func report(_ preview: PreviewMesh, features: [CADFeatureID], solids: Set<Int>) throws -> CADMeasurementReport {
        guard let topology = preview.topology else {
            throw LADError.message("Rebuild the design to enable precise measurements.")
        }
        guard features.allSatisfy(topology.contains), solids.allSatisfy({ $0 >= 0 && $0 < preview.solids }),
              !features.isEmpty || !solids.isEmpty else {
            throw LADError.message("Select a part, face, edge, or vertex to measure.")
        }
        var metrics: [CADMeasurementMetric] = []
        func add(_ id: String, _ label: String, _ values: [Double], _ unit: CADMeasurementUnit) {
            metrics.append(CADMeasurementMetric(id: id, label: label, values: values, unit: unit))
        }
        for (index, id) in features.enumerated() {
            let prefix = features.count > 1 || !solids.isEmpty ? "\(id.kind.title) \(index + 1) · " : ""
            func value(_ key: String, _ label: String, _ values: [Double], _ unit: CADMeasurementUnit) {
                add(id.id + ":" + key, prefix + label, values, unit)
            }
            switch id.kind {
            case .vertex:
                value("position", "Coordinates X, Y, Z", topology.vertex(for: id)!.position, .length)
            case .edge:
                let edge = topology.edge(for: id)!
                value("length", edge.type == "CIRCLE" ? (edge.closed == true ? "Circumference" : "Arc length") : "Length", [edge.length], .length)
                if let radius = edge.radius { value("radius", "Radius", [radius], .length) }
                if let diameter = edge.diameter { value("diameter", "Diameter", [diameter], .length) }
                if let center = edge.center { value("center", "Center", center, .length) }
                if let radius = edge.majorRadius { value("majorRadius", "Major radius", [radius], .length) }
                if let radius = edge.minorRadius { value("minorRadius", "Minor radius", [radius], .length) }
                if let axis = edge.axis { value("axis", "Axis direction", axis, .scalar) }
                if let direction = edge.direction { value("direction", "Line direction", direction, .scalar) }
                if let angle = edge.sweepDegrees { value("sweep", "Sweep angle", [angle], .angle) }
                if let start = edge.startPoint, let end = edge.endPoint {
                    value("start", "Start X, Y, Z", start, .length)
                    value("end", "End X, Y, Z", end, .length)
                    if edge.closed != true { value("chord", "Chord length", [distance(start, end)], .length) }
                }
            case .face:
                let face = topology.face(for: id)!
                value("area", "Area", [face.area], .area)
                if let perimeter = face.perimeter { value("perimeter", "Perimeter", [perimeter], .length) }
                value("center", "Surface centroid", face.center, .length)
                if let normal = face.normal { value("normal", "Plane normal", normal, .scalar) }
                if let radius = face.radius { value("radius", "Radius", [radius], .length) }
                if let radius = face.majorRadius { value("majorRadius", "Major radius", [radius], .length) }
                if let radius = face.minorRadius { value("minorRadius", "Minor radius", [radius], .length) }
                if let diameter = face.diameter { value("diameter", "Diameter", [diameter], .length) }
                if let axis = face.axis { value("axis", "Axis direction", axis, .scalar) }
                if let angle = face.semiAngleDegrees { value("semiAngle", "Cone half-angle", [angle], .angle) }
            }
        }
        if !solids.isEmpty {
            let parts = topology.parts.filter { solids.contains($0.solidIndex) }
            guard parts.count == solids.count, parts.allSatisfy({ $0.volume.isFinite && $0.volume > 0 && $0.area.isFinite && $0.area > 0 && $0.bounds.count == 6 && $0.centroid.count == 3 }) else {
                throw LADError.message("The selected parts are no longer available. Select them again.")
            }
            let volume = parts.reduce(0) { $0 + $1.volume }
            let area = parts.reduce(0) { $0 + $1.area }
            guard volume.isFinite, volume > 0, area.isFinite else { throw LADError.message("The selected parts have invalid measurement metadata.") }
            let minimum = (0..<3).map { axis in parts.map { $0.bounds[axis] }.min()! }
            let maximum = (0..<3).map { axis in parts.map { $0.bounds[axis + 3] }.max()! }
            let centroid = (0..<3).map { axis in parts.reduce(0) { $0 + $1.centroid[axis] * $1.volume } / volume }
            add("parts:count", "Parts", [Double(parts.count)], .scalar)
            add("parts:volume", "Volume", [volume], .volume)
            add("parts:area", "Surface area", [area], .area)
            add("parts:size", "Size X, Y, Z", zip(maximum, minimum).map(-), .length)
            add("parts:minimum", "Minimum X, Y, Z", minimum, .length)
            add("parts:maximum", "Maximum X, Y, Z", maximum, .length)
            add("parts:centroid", "Volume centroid", centroid, .length)
        }
        let selectedEdges = features.filter { $0.kind == .edge }.compactMap { topology.edge(for: $0) }
        if selectedEdges.count > 1 { add("edges:totalLength", "Total edge length", [selectedEdges.reduce(0) { $0 + $1.length }], .length) }
        let selectedFaces = features.filter { $0.kind == .face }.compactMap { topology.face(for: $0) }
        if selectedFaces.count > 1 {
            add("faces:totalArea", "Total face area", [selectedFaces.reduce(0) { $0 + $1.area }], .area)
            let perimeters = selectedFaces.compactMap(\.perimeter)
            if !perimeters.isEmpty { add("faces:totalPerimeter", "Total face perimeter", [perimeters.reduce(0, +)], .length) }
        }
        var closestPoints: [[Double]]?, closestFeatures: [CADFeatureID?]?
        if features.count == 2, solids.isEmpty, features.allSatisfy({ $0.kind == .vertex }) {
            let first = topology.vertex(for: features[0])!.position, second = topology.vertex(for: features[1])!.position
            add("pair:distance", "Distance", [distance(first, second)], .length)
            add("pair:delta", "Delta X, Y, Z", subtract(second, first), .length)
            closestPoints = [first, second]
            closestFeatures = features
        }
        if features.count == 3, solids.isEmpty, features.allSatisfy({ $0.kind == .vertex }) {
            let points = features.map { topology.vertex(for: $0)!.position }
            let a = subtract(points[0], points[1]), b = subtract(points[2], points[1])
            let lengths = [distance(points[0], points[1]), distance(points[1], points[2]), distance(points[2], points[0])]
            if lengths[0] > 1e-12, lengths[1] > 1e-12 {
                add("triangle:angle", "Angle at second vertex", [acos(max(-1, min(1, dot(a, b) / (lengths[0] * lengths[1])))) * 180 / .pi], .angle)
            }
            let cross = [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
            add("triangle:area", "Triangle area", [sqrt(dot(cross, cross)) / 2], .area)
            add("triangle:perimeter", "Triangle perimeter", [lengths.reduce(0, +)], .length)
            add("triangle:sides", "Triangle sides", lengths, .length)
        }
        let title: String
        if features.count == 1 && solids.isEmpty {
            let id = features[0]
            switch id.kind {
            case .vertex: title = "Vertex"
            case .edge: title = topology.edge(for: id)!.type.lowercased().capitalized + " edge"
            case .face: title = topology.face(for: id)!.type.lowercased().capitalized + " face"
            }
        } else { title = "Measurements" }
        return CADMeasurementReport(title: title, metrics: metrics, features: features, solidIndices: solids.sorted(), closestPoints: closestPoints,
                                    closestFeatures: closestFeatures)
    }

    /// Part selections report the mass of their exact native volumes at each
    /// part's material density. Unassigned parts contribute no mass.
    static func addingMass(to report: CADMeasurementReport, topology: CADTopology?,
                           densities: [Int: Double]) -> CADMeasurementReport {
        guard !report.solidIndices.isEmpty, let topology else { return report }
        let selected = Set(report.solidIndices)
        let parts = topology.parts.filter { selected.contains($0.solidIndex) }
        guard parts.count == selected.count else { return report }
        let mass = parts.reduce(0) { $0 + PartMaterial.mass(volume: $1.volume, density: densities[$1.solidIndex] ?? 0) }
        guard mass.isFinite else { return report }
        var result = report
        let metric = CADMeasurementMetric(id: "parts:mass", label: "Mass", values: [mass], unit: .mass)
        result.metrics.removeAll { $0.id == metric.id }
        let index = result.metrics.firstIndex { $0.id == "parts:volume" }.map { $0 + 1 } ?? result.metrics.endIndex
        result.metrics.insert(metric, at: index)
        return result
    }

    private static func subtract(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map(-) }
    private static func dot(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
    private static func distance(_ a: [Double], _ b: [Double]) -> Double { let delta = subtract(a, b); return sqrt(dot(delta, delta)) }
}
