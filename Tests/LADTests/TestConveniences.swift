import Foundation
@testable import LAD

// Sample values, and shorter ways to call what the app calls.

extension ModelSpec {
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
}

extension AppState {
    /// Chooses a color for the parts a context menu on this one applies to, as
    /// the color editor does.
    func setPartColor(_ choice: PartColorChoice, for nodeID: String) {
        beginPartColorEdit(for: nodeID)
        guard let editor = partColorEditor else { return }
        applyPartColorEdit(choice, editor: editor.id)
    }

    /// Chooses a complete color. Nil is the opaque neutral finish.
    func setPartColor(_ color: PartColor?, for nodeID: String) {
        setPartColor(PartColorChoice(hue: color ?? PartColorState.defaultFinish, opacity: color?.alpha ?? 1), for: nodeID)
    }
}

extension AssemblyCoupling {
    static func linear(id: String, driver: String, follower: String, ratio: Double, offset: Double = 0) -> Self {
        Self(id: id, type: .linear, driver: driver, follower: follower, ratio: ratio, offset: offset)
    }

    static func table(id: String, driver: String, follower: String, samples: [[Double]],
                      period: Double? = nil, advance: Double? = nil) -> Self {
        Self(id: id, type: .table, driver: driver, follower: follower, samples: samples, period: period, advance: advance)
    }
}

extension CADAgentRenderer {
    /// The image a viewport shows, with its camera and visibility.
    static func captureWithMetadata(view: CADSceneView) async throws -> (png: Data, metadata: [String: Any]) {
        guard try await view.waitForCaptureResources(until: .now + .seconds(30)) else {
            throw LADError.message("The viewport was not prepared.")
        }
        let scale = view.window?.backingScaleFactor ?? 1
        return try await snapshotWithMetadata(of: view, width: Int((view.bounds.width * scale).rounded()),
                                              height: Int((view.bounds.height * scale).rounded()))
    }

    static func capturePNG(view: CADSceneView) async throws -> Data {
        try await captureWithMetadata(view: view).png
    }
}

extension CADGeometryCache {
    /// The geometry a build of `spec` would display, if this engine displayed it.
    func preview(for spec: ModelSpec, print: Bool = false, python: String) async -> PreviewMesh? {
        guard case let .display(preview) = await entry(for: spec, print: print, python: python) else { return nil }
        return preview
    }
}

extension CameraRig {
    /// Pixel coordinates with a bottom-left origin.
    func project(_ point: SIMD3<Double>, width: Double, height: Double) -> SIMD2<Double> {
        projection(width: width, height: height).project(point).screen
    }
}

extension ProjectArchive.Asset {
    func data() throws -> Data {
        switch self {
        case .data(let data): return data
        case .image(let image): return try image.data()
        }
    }
}

extension ProjectLibrary {
    @discardableResult
    mutating func addDocument(named name: String, data: Data, in folderID: UUID?, by contributor: ProjectLibraryContributor,
                              at date: Date = Date(), replacing: Bool = false) throws -> UUID {
        try addDocument(ProjectLibraryDocument(name: name, data: data), in: folderID, by: contributor, at: date, replacing: replacing)
    }
}

extension ProjectWindowCoordinator {
    @discardableResult
    func register(_ state: AppState, id: UUID, sourceURL: URL?) -> Bool {
        register(ProjectWindowSession(state: state), id: id, sourceURL: sourceURL)
    }
}

extension STEPIndividualExport.Part {
    init(name: String, solidIndices: [Int]) {
        self.init(name: name, solidIndices: solidIndices, fileName: "\(name).step")
    }
}
