import Foundation
import XCTest
@testable import LAD

final class EngineSTEPNameTests: XCTestCase {
    @MainActor
    func testNamesReachTheFilesAndNewOnesMakeNewFiles() async throws {
        let (service, preview) = try await built()
        let native = URL(fileURLWithPath: try XCTUnwrap(preview.brepPath))
        defer { try? FileManager.default.removeItem(at: native.deletingLastPathComponent()) }
        let lid = part("Lid", 0), pin = part("Pin", 1)
        let designs = [("Lamp", [folder("Arm", [lid, pin])], "Lamp{Arm{Lid, Pin}}"),
                       ("Lamp", [folder("Arm", [part("Größe 1/2 'A'", 0), pin])], "Lamp{Arm{Größe 1/2 'A', Pin}}"),
                       ("Lamp", [folder("腕", [lid, pin])], "Lamp{腕{Lid, Pin}}"),
                       ("Lamp", [folder("Arm", [pin, lid])], "Lamp{Arm{Pin, Lid}}"),
                       ("Lamp", [folder("Arm", [lid]), pin], "Lamp{Arm{Lid}, Pin}"),
                       ("Lamp", [folder("Arm", [lid]), folder("Empty", []), pin], "Lamp{Arm{Lid}, Pin}"),
                       ("Lamp", [lid, part("Lid", 1)], "Lamp{Lid, Lid}"),
                       ("Lantern", [lid, pin], "Lantern{Lid, Pin}")]
        var files: [(whole: Data, parts: [Data])] = []
        for (name, nodes, tree) in designs {
            let names = STEPItem(design: name, parts: nodes)
            let whole = try await service.exportSTEP(preview, names: names, python: EngineService.defaultPython, threads: 2)
            let parts = try await service.exportSTEPParts(preview, parts: [[1], [0]], names: names,
                                                          python: EngineService.defaultPython, threads: 2)
            let actual = try await stepTree(whole)
            XCTAssertEqual(actual, tree)
            files.append((whole, parts))
        }
        let trees = try await [stepTree(files[0].parts[0]), stepTree(files[0].parts[1]), stepTree(files[4].parts[0])]
        XCTAssertEqual(trees, ["Lamp{Arm{Pin}}", "Lamp{Arm{Lid}}", "Lamp{Pin}"])

        try FileManager.default.removeItem(at: native)
        // The cache keeps the last eight exports, two for each design here.
        for ((name, nodes, _), file) in zip(designs, files).suffix(4) {
            let names = STEPItem(design: name, parts: nodes)
            let whole = try await service.exportSTEP(preview, names: names, python: "/missing/python", threads: 1)
            let parts = try await service.exportSTEPParts(preview, parts: [[1], [0]], names: names, python: "/missing/python", threads: 1)
            XCTAssertEqual(whole, file.whole, "An export under the same names must not be made again.")
            XCTAssertEqual(parts, file.parts)
        }
        do {
            _ = try await service.exportSTEP(preview, names: STEPItem(design: "Lamp", parts: [lid, part("Axle", 1)]),
                                             python: "/missing/python", threads: 1)
            XCTFail("An export must not have the names of another.")
        } catch EngineExportError.nativeArtifactUnavailable {}
    }

    @MainActor
    func testAnExportWithNamesIsNotTheFileThatVerifiedTheDesign() async throws {
        let (service, preview) = try await built(verified: true)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: preview.stepPath).deletingLastPathComponent()) }
        let names = STEPItem(design: "Lamp", parts: [part("Lid", 0), part("Pin", 1)])
        let exported = try await service.exportSTEP(preview, names: names, python: EngineService.defaultPython, threads: 2)
        let tree = try await stepTree(exported)
        XCTAssertEqual(tree, "Lamp{Lid, Pin}")
    }

    private func part(_ name: String, _ solid: Int) -> PartNode {
        PartNode(id: "solid/\(solid)", name: name, solidIndices: [solid])
    }

    private func folder(_ name: String, _ children: [PartNode]) -> PartNode {
        PartNode(id: "folder/\(name)", name: name, solidIndices: [], children: children)
    }

    @MainActor
    private func built(verified: Bool = false) async throws -> (EngineService, PreviewMesh) {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for tests of names in STEP files.")
        }
        let service = EngineService()
        let model = ModelSpec(title: "Two boxes", summary: "Names in STEP files.", units: "mm", script: """
        result=cq.Assembly(name='Parts')
        result.add(cq.Solid.makeBox(2,3,4), name='First')
        result.add(cq.Solid.makeBox(5,2,3), name='Second', loc=cq.Location((20,7,9)))
        """)
        return (service, try await verified ? service.build(model, python: EngineService.defaultPython, threads: 2)
                                            : service.buildPreview(model, python: EngineService.defaultPython, threads: 2))
    }
}
