import Foundation
import XCTest
@testable import LAD

/// A saved design whose validation receipt no longer matches displays first and
/// then earns its receipt; one that fails verification is reported, still shown.
final class AppStateReplayVerificationTests: XCTestCase {
    @MainActor
    func testStaleReceiptReplayDisplaysFirstThenRecordsItsReceipt() async throws {
        let (state, directory) = try fixture()
        defer { state.cancel(); try? FileManager.default.removeItem(at: directory) }
        let stale = String(repeating: "0", count: 64)
        let revision = ProjectRevision(model: ModelSpec(title: "Box", summary: "A box.", units: "mm",
                                                        script: "result = cq.Solid.makeBox(2,3,4)"),
                                       validatedHash: stale)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await wait { state.mesh != nil }
        let pending = try XCTUnwrap(state.mesh?.pendingValidationHash, "The design displays before its exact checks.")
        try await wait { state.revisions[0].validatedHash != stale }
        XCTAssertEqual(state.revisions[0].validatedHash, pending)
        XCTAssertEqual(state.revisions[0].preview?.validatedHash, pending)
        XCTAssertNil(state.error)
    }

    @MainActor
    func testFailedReplayVerificationIsReportedWithoutRemovingTheDesign() async throws {
        let (state, directory) = try fixture()
        defer { state.cancel(); try? FileManager.default.removeItem(at: directory) }
        let revision = ProjectRevision(model: ModelSpec(title: "Invalid edge curve", summary: "A curve defect.", units: "mm", script: """
            from OCP.BRep import BRep_Builder, BRep_Tool
            from OCP.gp import gp_Vec2d
            result = cq.Solid.makeBox(2,3,4)
            face = result.Faces()[0]
            edge = face.Edges()[0]
            curve = BRep_Tool.CurveOnSurface_s(edge.wrapped, face.wrapped, 0., 0.)
            BRep_Builder().UpdateEdge(edge.wrapped, curve.Translated(gp_Vec2d(0.001,0)), face.wrapped, 1e-7)
            """))
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await wait { state.error != nil }
        XCTAssertTrue(state.error?.contains("BRepCheck_InvalidCurveOnSurface") == true, state.error ?? "")
        XCTAssertNotNil(state.mesh, "A failed verification leaves the displayed design in place.")
        XCTAssertNil(state.revisions[0].validatedHash)
    }

    /// A closed design's checks end without waiting for their turn.
    @MainActor
    func testClosingADesignStopsItsVerification() async throws {
        let ended = expectation(description: "The closed design's checks ended while the verifier was busy.")
        let release = try await {
            let (state, directory) = try fixture()
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let release = try await blockVerifier(of: state.engine)
            try await showBox(in: state)
            let checks = try XCTUnwrap(state.engine.startVerification(XCTUnwrap(state.mesh), python: EngineService.defaultPython, threads: 1))
            Task {
                if case .failure(let error) = await checks.result, error is CancellationError { ended.fulfill() }
            }
            state.cancelForClosing()
            return release
        }()
        await fulfillment(of: [ended], timeout: 20)
        release()
    }

    /// Closing can be called off: the design then still earns its receipt.
    @MainActor
    func testADesignThatStaysOpenFinishesItsVerification() async throws {
        let (state, directory) = try fixture()
        defer { state.cancel(); try? FileManager.default.removeItem(at: directory) }
        let release = try await blockVerifier(of: state.engine)
        try await showBox(in: state)
        state.cancelForClosing()
        try await Task.sleep(for: .milliseconds(200))
        state.continueShowing()
        release()
        try await wait { state.revisions[0].validatedHash != nil }
        XCTAssertEqual(state.revisions[0].validatedHash, state.mesh?.pendingValidationHash)
        XCTAssertNil(state.error)
    }

    /// Show a saved design that has no receipt.
    @MainActor
    private func showBox(in state: AppState) async throws {
        let revision = ProjectRevision(model: ModelSpec(title: "Box", summary: "A box.", units: "mm",
                                                        script: "result = cq.Solid.makeBox(2,3,4)"))
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try await wait { state.mesh != nil }
    }

    /// Keep the verifier busy until the returned action runs: it reads its
    /// request from a pipe nobody writes.
    @MainActor
    private func blockVerifier(of engine: EngineService) async throws -> () -> Void {
        let verifier = engine.verifier
        let stuck = try await verifier.requestFolder()
        XCTAssertEqual(mkfifo(stuck.folder.appendingPathComponent("request.json").path, 0o600), 0)
        let python = try await CADRuntimeManager.resolvePython(EngineService.defaultPython)
        let blocking = Task { try await verifier.perform(folder: stuck.folder, threads: 1, python: python) }
        while await !verifier.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        return { withExtendedLifetime(stuck) { blocking.cancel() } }
    }

    @MainActor
    private func fixture() throws -> (AppState, URL) {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to verify saved design replays.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-replay-verification-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults), directory)
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(90)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
}
