import AppKit
import XCTest
@testable import LAD

final class AppStateFaceDXFExportTests: XCTestCase {
    func testDefaultNameJoinsTheDesignAndTheFacesOwningPart() {
        let tree = [PartNode(id: "case", name: "Case", solidIndices: [], children: [
            PartNode(id: "lid", name: "Lid", solidIndices: [1]),
            PartNode(id: "base", name: "Base", solidIndices: [0])
        ])]
        XCTAssertEqual(FaceDXFExport.partName(for: 1, in: tree), "Lid")
        XCTAssertEqual(FaceDXFExport.partName(for: 0, in: tree), "Base")
        XCTAssertEqual(FaceDXFExport.partName(for: 4, in: tree), "Part 5")
        XCTAssertEqual(FaceDXFExport.fileName(project: "Tentacle PCB Case", part: "Lid"), "Tentacle PCB Case - Lid.dxf")
        XCTAssertEqual(FaceDXFExport.fileName(project: "Étagère", part: "Shelf (left)"), "Étagère - Shelf (left).dxf")
        XCTAssertEqual(FaceDXFExport.fileName(project: ".Rack", part: "Rail 2/3: top"), "Rack - Rail 2 3  top.dxf",
                       "Path separators and hidden-file prefixes never reach the save dialog.")
        XCTAssertEqual(FaceDXFExport.fileName(project: String(repeating: "n", count: 220), part: "Lid.step"),
                       String(repeating: "n", count: 214) + " - Lid.dxf", "A long design name leaves room for the part's.")
        XCTAssertEqual(FaceDXFExport.fileName(project: "Rack", part: String(repeating: "n", count: 300)), "Design - " + String(repeating: "n", count: 220) + ".dxf")
    }

    func testDXFValidationRequiresACompleteDrawing() throws {
        let drawing = Data("  0\nSECTION\n  2\nHEADER\n  0\nENDSEC\n  0\nEOF\n".utf8)
        XCTAssertNoThrow(try EngineService.validateDXF(drawing))
        XCTAssertNoThrow(try EngineService.validateDXF(Data("  0\r\nSECTION\r\n  0\r\nEOF\r\n".utf8)))
        XCTAssertThrowsError(try EngineService.validateDXF(Data()))
        XCTAssertThrowsError(try EngineService.validateDXF(drawing.dropLast(4)), "A truncated drawing has no EOF marker.")
        XCTAssertThrowsError(try EngineService.validateDXF(Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8)))
    }

    @MainActor
    func testExportsTheSelectedFlatFaceFromTheDisplayedGeometry() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native DXF export regression test.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-face-DXF-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let preferences = TestPreferences()
        preferences.defaults.set(2, forKey: "workerThreads")
        let model = ModelSpec(title: "Face DXF fixture", summary: "A box and a pin.", units: "mm", script: """
        result=cq.Assembly(name='Parts', metadata={'lad_id':'parts'})
        result.add(cq.Solid.makeCylinder(1,2), name='Pin', metadata={'lad_id':'pin'})
        result.add(cq.Solid.makeBox(5,2,3), name='Lid', loc=cq.Location((20,7,9)), metadata={'lad_id':'lid'})
        """)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        defer {
            state.cancel()
            engine.cancel()
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: preview.stepPath).deletingLastPathComponent())
            try? FileManager.default.removeItem(at: directory)
        }
        let parts = try XCTUnwrap(preview.parts)
        let revision = ProjectRevision(model: model, preview: preview, partLayout: PartLayout(nodes: parts), parts: parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let topology = try XCTUnwrap(state.mesh?.topology)
        let lid = try XCTUnwrap(parts.flatMap(\.flattened).first { $0.name == "Lid" }?.solidIndices.first)
        let top = try XCTUnwrap(topology.faces.first { $0.id.solidIndex == lid && $0.normal == [0, 0, 1] }).id
        let curved = try XCTUnwrap(topology.faces.first { $0.type == "CYLINDER" }).id
        XCTAssertEqual(FaceDXFExport.partName(for: top.solidIndex, in: state.partTree), "Lid")

        let rejected = directory.appendingPathComponent("curved.dxf")
        XCTAssertFalse(state.canExportFaceDXF(curved))
        state.exportFaceDXF(curved, to: rejected)
        XCTAssertFalse(state.isWorking)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.path))

        let url = directory.appendingPathComponent("Face DXF fixture - Lid.dxf")
        XCTAssertTrue(state.canExportFaceDXF(top))
        state.exportFaceDXF(top, to: url)
        XCTAssertTrue(state.isWorking)
        let deadline = ContinuousClock.now + .seconds(30)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(state.isWorking, "The native DXF export must finish.")
        XCTAssertNil(state.error)
        XCTAssertEqual(state.notice, "DXF exported · Face DXF fixture - Lid.dxf")
        let drawing = try Data(contentsOf: url)
        XCTAssertNoThrow(try EngineService.validateDXF(drawing))
        // The lid's 5 x 2 top face is centered on its centroid, with world X and Y as the drawing's axes.
        let points = entityPoints(in: String(decoding: drawing, as: UTF8.self))
        XCTAssertEqual(points.count, 8, "Four lines, each with a start and an end.")
        XCTAssertEqual(points.map(\.x).min() ?? .nan, -2.5, accuracy: 1e-9)
        XCTAssertEqual(points.map(\.x).max() ?? .nan, 2.5, accuracy: 1e-9)
        XCTAssertEqual(points.map(\.y).min() ?? .nan, -1, accuracy: 1e-9)
        XCTAssertEqual(points.map(\.y).max() ?? .nan, 1, accuracy: 1e-9)
        XCTAssertEqual(state.revisions.map(\.id), [revision.id])

        // Another version showing meanwhile leaves the drawing as it was chosen.
        let other = ProjectRevision(model: .bracket, preview: BoxPreview.make([[0, 0, 0, 9, 9, 9]], path: "/tmp/other"))
        state.revisions = [revision, other]
        state.notice = nil
        let underWay = directory.appendingPathComponent("under way.dxf")
        state.exportFaceDXF(top, to: underWay)
        state.selectedRevisionID = other.id
        try await wait("the drawing is exported") { state.notice != nil || state.error != nil }
        XCTAssertEqual(state.notice, "DXF exported · under way.dxf")
        XCTAssertFalse(state.isWorking)
        XCTAssertEqual(state.activity, "Ready")
        XCTAssertEqual(entityPoints(in: try String(contentsOf: underWay, encoding: .utf8)).map(\.x).max() ?? .nan, 2.5, accuracy: 1e-9)

        // An agent's version, committed while the dialog is open, is exported only when chosen.
        guard NSSavePanel.perform(NSSelectorFromString("savePanel")) != nil else { throw XCTSkip("Save panels are unavailable.") }
        var longer = model
        longer.script = model.script.replacingOccurrences(of: "makeBox(5,2,3)", with: "makeBox(7,2,3)")
        let newer = try await engine.buildPreview(longer, python: EngineService.defaultPython, threads: 2)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: newer.stepPath).deletingLastPathComponent()) }
        state.newProjectWithSubmittedRequest()
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let chosen = directory.appendingPathComponent("chosen.dxf")
        state.runExportPanel = { _ in
            do {
                let id = UUID()
                try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: "agent", name: "Agent"), request: "Lengthen it")
                let snapshot = state.agentSnapshot()
                _ = try state.commitExternalAgent(ProjectAgentCandidate(model: longer, preview: newer, colorChanges: []), taskID: id, artifactID: "candidate",
                                                  expectedStateToken: snapshot.stateToken, key: "lengthen", snapshot: snapshot)
            } catch { XCTFail("\(error)") }
            return chosen
        }
        state.exportFaceDXF(top)
        XCTAssertFalse(state.isWorking)
        XCTAssertEqual(state.error, "“chosen.dxf” was not exported because the design changed in the meantime. Export it again to save the design as it is now.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))
        state.runExportPanel = { _ in chosen }
        state.exportFaceDXF(top)
        try await wait("the drawing is exported") { !state.isWorking }
        XCTAssertNil(state.error)
        XCTAssertEqual(entityPoints(in: try String(contentsOf: chosen, encoding: .utf8)).map(\.x).max() ?? .nan, 3.5, accuracy: 1e-9)
    }

    @MainActor
    private func wait(_ description: String, line: UInt = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Timed out waiting until \(description).", line: line)
    }

    /// Entity start/end coordinates (group codes 10/20 and 11/21).
    private func entityPoints(in drawing: String) -> [(x: Double, y: Double)] {
        let lines = drawing.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var pairs = stride(from: 0, to: lines.count - 1, by: 2).map { (lines[$0], lines[$0 + 1]) }
        guard let start = pairs.firstIndex(where: { $0 == ("2", "ENTITIES") }) else { return [] }
        pairs = Array(pairs[(start + 1)...].prefix { $0 != ("0", "ENDSEC") })
        var points = [(x: Double, y: Double)](), x: Double?
        for (code, value) in pairs {
            if code == "10" || code == "11" { x = Double(value) }
            if code == "20" || code == "21", let pending = x, let y = Double(value) { points.append((pending, y)); x = nil }
        }
        return points
    }
}
