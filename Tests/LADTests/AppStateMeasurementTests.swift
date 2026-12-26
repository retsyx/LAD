import XCTest
@testable import LAD

/// A measurement goes on while what it measures is still selected and shown,
/// whatever other work of the design ends.
final class AppStateMeasurementTests: XCTestCase {
    /// Two cubes of 10 mm, 7 mm apart.
    private static let program = """
    result = (cq.Assembly(name="Kit", metadata={"lad_id": "kit"})
        .add(cq.Solid.makeBox(10, 10, 10), name="Base", metadata={"lad_id": "base"})
        .add(cq.Solid.makeBox(10, 10, 10, cq.Vector(17, 0, 0)), name="Lid", metadata={"lad_id": "lid"}))
    """

    @MainActor
    func testStoppingARequestKeepsTheMeasurement() async throws {
        let state = try await builtDesign()
        state.prompt = "How far apart are they?"
        state.submit()
        XCTAssertTrue(state.hasRequestInProgress, state.error ?? "")
        state.selectParts([0, 1])
        XCTAssertTrue(state.isMeasuring)

        state.stopGeneration()
        XCTAssertFalse(state.isWorking)
        try await assertMeasures(state)
        await state.prepareToQuit()
    }

    /// The shown design stays until it is built again, also when that is
    /// stopped or fails.
    @MainActor
    func testBuildingAgainKeepsTheMeasurementUntilTheNewDesignIsShown() async throws {
        let state = try await builtDesign()
        state.selectParts([0, 1])
        state.rebuild()
        XCTAssertTrue(state.isWorking)
        state.stopGeneration()
        try await assertMeasures(state)

        state.rebuild()
        try await wait("The design was not built again.") { !state.isWorking }
        XCTAssertNil(state.error)
        XCTAssertEqual(state.selectedSolids, [])
        XCTAssertFalse(state.isMeasuring)
        XCTAssertNil(state.measurementReport)
        await state.prepareToQuit()
    }

    /// Another version ends the measurement of the former one.
    @MainActor
    func testAnotherVersionEndsTheMeasurement() async throws {
        let state = try await builtDesign()
        let other = ProjectRevision(model: ModelSpec(title: "Kit", summary: "Two cubes.", units: "mm", script: Self.program),
                                    preview: BoxPreview.make([[0, 0, 0, 1, 1, 1]], path: "/tmp/other/model.step"))
        state.revisions.append(other)
        state.selectParts([0, 1])
        XCTAssertTrue(state.isMeasuring)
        state.selectRevision(other.id)
        XCTAssertFalse(state.isMeasuring)
        XCTAssertNil(state.measurementReport)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(state.measurementReport)
        XCTAssertNil(state.measurementError)
        await state.prepareToQuit()
    }

    /// Quitting ends the measurement. The user cancels, and it starts again.
    @MainActor
    func testCancelingQuitMeasuresAgain() async throws {
        let open = try await builtDesign(), unsaved = try await builtDesign(savesIn: "missing-parent/LAD")
        var wasMeasured = true
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, saveUnsavedProject: { _ in
            // Longer than the measurement takes.
            try? await Task.sleep(for: .seconds(1))
            wasMeasured = Self.distance(in: open) != nil
            return false
        })
        coordinator.register(open, id: UUID(), sourceURL: nil)
        coordinator.register(unsaved, id: UUID(), sourceURL: nil)
        open.selectParts([0, 1])
        XCTAssertTrue(open.isMeasuring)
        let quits = await coordinator.prepareToQuit()
        XCTAssertFalse(quits)
        XCTAssertFalse(wasMeasured, "Nobody sees a measurement while LAD quits.")
        try await assertMeasures(open)
        await open.prepareToQuit()
        await unsaved.prepareToQuit()
    }

    // MARK: Fixture

    /// A design whose version is built and shown, with an agent that never
    /// answers.
    @MainActor
    private func builtDesign(savesIn folder: String = "LAD") async throws -> AppState {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to measure native geometry.")
        }
        let codex = try FakeCodex(responseJSON: "{}", delay: 600)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: codex.directory.appendingPathComponent(folder)),
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences(codex: codex.executable.path).defaults)
        addTeardownBlock { @MainActor in
            state.cancel()
            codex.remove()
        }
        state.start(restoringRecent: false)
        state.newProjectWithSubmittedRequest()
        state.selectAgentVendor(.codex)
        let revision = ProjectRevision(model: ModelSpec(title: "Kit", summary: "Two cubes.", units: "mm", script: Self.program))
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await wait("The design was not built.") { !state.isWorking }
        XCTAssertNil(state.error)
        XCTAssertEqual(state.mesh?.solids, 2)
        return state
    }

    @MainActor
    private static func distance(in state: AppState) -> Double? {
        state.measurementReport?.metrics.first { $0.id == "pair:distance" }?.values.first
    }

    @MainActor
    private func assertMeasures(_ state: AppState, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertTrue(state.isMeasuring || Self.distance(in: state) != nil, "It is not measured.", file: file, line: line)
        try await wait("It was not measured.") { !state.isMeasuring }
        XCTAssertNil(state.measurementError, file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(Self.distance(in: state), file: file, line: line), 7, accuracy: 1e-9, file: file, line: line)
    }

    @MainActor
    private func wait(_ failure: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message(failure) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
