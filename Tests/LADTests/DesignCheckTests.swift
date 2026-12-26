import Foundation
import XCTest
@testable import LAD

/// `lad.checking`: the agent's builds run a program's design checks, and
/// displaying the saved design skips them.
final class DesignCheckTests: XCTestCase {
    /// A slot whose cut misses the plate, so the check of its passage fails.
    private static let program = """
    plate = cq.Workplane("XY").box(40, 20, 6).val()
    passage = cq.Solid.makeBox(4, 30, 10, cq.Vector(-2, -15, -5))
    plate = plate.cut(passage.translate((0, 0, 20)))
    if lad.checking and plate.intersect(passage).Volume() > 1e-6:
        raise ValueError("The slot passage is blocked")
    result = plate
    """

    @MainActor
    func testAgentBuildsRunDesignChecksAndDisplayingTheDesignSkipsThem() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build designs with the native CAD runtime.")
        }
        let root = try temporaryFolder("workspace")
        try Data(Self.program.utf8).write(to: root.appendingPathComponent("program.py"))
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: nil, currentPreview: nil, engine: EngineService())
        defer { tools.cancel() }
        do {
            _ = try await tools.handle(name: "lad_build", arguments: ["programPath": "program.py"])
            XCTFail("The agent's build runs the design check")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("The slot passage is blocked"), error.localizedDescription)
        }

        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: try temporaryFolder("autosaves")),
                             geometryCache: nil, defaults: TestPreferences().defaults)
        defer { state.cancel() }
        let revision = ProjectRevision(model: ModelSpec(title: "Plate", summary: "Design check fixture.", units: "mm",
                                                        script: Self.program))
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let deadline = ContinuousClock.now + .seconds(120)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(state.error)
        XCTAssertEqual(state.mesh?.solids, 1, "Displaying the saved design skips its checks")
    }

    private func temporaryFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-design-checks-\(name)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
