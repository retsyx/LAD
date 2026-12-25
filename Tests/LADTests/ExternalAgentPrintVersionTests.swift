import Foundation
import XCTest
@testable import LAD

/// The 3D printing version checked for an external agent's commit is the one
/// LAD shows and exports, and stays only as long as its design version's build.
@MainActor
final class ExternalAgentPrintVersionTests: XCTestCase {
    private static func program(height: Int) -> String {
        """
        result = cq.Solid.makeBox(10, 10, \(height))
        if lad.print:
            result = result.fuse(cq.Solid.makeBox(4, 4, 1, cq.Vector(0, 0, \(height)))).clean()
        """
    }

    func testTheCheckedPrintingVersionIsNotBuiltAgain() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build the 3D printing version of an external agent's design.")
        }
        let builds = EngineBuildCounter()
        defer { builds.stop() }
        let state = try state(python: nil)
        // Built only for the commit, and before it by the agent; seen after the
        // commit, and while it is made.
        for (index, height) in [2, 3].enumerated() {
            let program = Self.program(height: height), task = try begin(in: state)
            let session = try ProjectAgentSession(id: task.id, python: EngineService.defaultPython, threads: 2,
                                                  current: task.snapshot.current, currentPreview: task.snapshot.preview, versions: task.snapshot.versions)
            defer { session.cancel() }
            let uploaded = try await session.uploadFile(data: Data(program.utf8), name: "box.py")
            var arguments: [String: Any] = ["programID": try XCTUnwrap(uploaded["fileID"]), "title": "Box \(height)", "summary": "A box."]
            let artifactID = try await build(arguments, in: session)
            if index == 1 {
                arguments["print"] = true
                _ = try await build(arguments, in: session)
            }
            let candidate = try await session.candidate(artifactID: artifactID)
            let printing = try XCTUnwrap(candidate.printPreview)
            XCTAssertNotEqual(printing.brepPath, candidate.preview.brepPath)
            XCTAssertEqual(builds.count(of: program), [1, 1], "One build of the design and one of its printing version check a commit.")

            let revisionID = try commit(candidate, task, in: state)
            session.cancel()
            if index == 0 { state.printVersionView = true }
            XCTAssertFalse(state.isPreparingPrintView, "The printing version is there already.")
            try await wait("the printing version shows") { !state.isPreparingPrintView }
            XCTAssertNil(state.error)
            XCTAssertEqual(state.selectedRevisionID, revisionID)
            XCTAssertEqual(state.displayedMesh?.brepPath, printing.brepPath)
            XCTAssertEqual(try XCTUnwrap(state.displayedMesh?.volume), Double(height) * 100 + 16, accuracy: 1e-6)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(printing.brepPath)), "It does not end with the agent's task.")

            let url = try XCTUnwrap(state.projectURL).deletingLastPathComponent().appendingPathComponent("printing \(height).step")
            state.exportSTEP(to: url, for3DPrinting: true)
            try await wait("the export is done") { !state.isWorking }
            XCTAssertNil(state.error)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(builds.count(of: program), [1, 1], "The views and the export build nothing again.")
        }
        state.selectRevision(state.revisions[0].id)
        XCTAssertFalse(state.isPreparingPrintView)
        XCTAssertEqual(try XCTUnwrap(state.displayedMesh?.volume), 216, accuracy: 1e-6, "Each version has its own printing version.")
    }

    func testARefusedCommitKeepsNothingAndAnOldVersionLetsGo() async throws {
        let state = try state(python: "/nonexistent/python")
        state.printVersionView = true
        var printing = try candidate("stale").printFolder
        try await wait("a candidate nobody commits is gone") { !printing.exists }

        // Refused since the design changed, and since the agent names a part the design does not have.
        for changed in [true, false] {
            try autoreleasepool {
                let offered = try candidate("refused", colors: changed ? [] : [CADPartColorChange(partID: "nobody", color: PartColor(red: 1, green: 0, blue: 0))])
                printing = offered.printFolder
                let task = try begin(in: state)
                if changed { try state.renameProject(to: "Renamed") }
                XCTAssertThrowsError(try commit(offered.candidate, task, in: state))
            }
            XCTAssertTrue(state.revisions.isEmpty)
            try await wait("the printing version of a refused commit is gone") { !printing.exists }
        }

        var folders: [Folder] = []
        for number in 0...AppState.retainedRevisionPreviews {
            try autoreleasepool {
                let offered = try candidate("version \(number)")
                folders.append(offered.printFolder)
                _ = try commit(offered.candidate, try begin(in: state), in: state)
                XCTAssertFalse(state.isPreparingPrintView)
                XCTAssertEqual(state.displayedMesh?.brepPath, offered.candidate.printPreview?.brepPath)
            }
        }
        // The design version that LAD keeps no geometry for keeps no printing version either.
        XCTAssertNil(state.revisions[0].preview)
        try await wait("the oldest printing version is gone") { !folders[0].exists }
        XCTAssertEqual(folders.dropFirst().map(\.exists), folders.dropFirst().map { _ in true })

        // Coloring the current design keeps the printing version of its build.
        let task = try begin(in: state), current = try XCTUnwrap(state.current), mesh = try XCTUnwrap(state.mesh)
        let other = try candidate("again")
        let colored = ProjectAgentCandidate(model: current, preview: mesh, printPreview: other.candidate.printPreview,
                                            colorChanges: [CADPartColorChange(partID: "body", color: PartColor(red: 1, green: 0, blue: 0))])
        XCTAssertEqual(try commit(colored, task, artifactID: "current", in: state), state.revisions.last?.id)
        XCTAssertEqual(state.displayedMesh?.brepPath.map { $0.hasPrefix(folders.last!.url.path) }, true)
        XCTAssertEqual(folders.last?.exists, true)
    }

    // MARK: Fixture

    private typealias AgentTask = (id: UUID, snapshot: ProjectAgentSnapshot)
    private struct Folder {
        let url: URL
        var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    }

    /// A candidate with a printing version whose build folder goes with its last copy.
    private func candidate(_ name: String, colors: [CADPartColorChange] = []) throws -> (candidate: ProjectAgentCandidate, printFolder: Folder) {
        func preview(_ height: Double) throws -> PreviewMesh {
            let artifacts = try EngineBuildArtifacts.create(in: FileManager.default.temporaryDirectory, token: UUID(), containsSTEP: false)
            var preview = BoxPreview.make([[0, 0, 0, 10, 10, height]], path: artifacts.folder.appendingPathComponent("model").path)
            preview.brepPath = artifacts.folder.appendingPathComponent("model.brep").path
            preview.parts = [PartNode(id: "body", name: "Body", solidIndices: [0])]
            preview.buildArtifacts = artifacts
            return preview
        }
        var design = try preview(2)
        design.printVersion = true
        let printing = try preview(3), folder = try XCTUnwrap(printing.buildArtifacts?.folder)
        return (ProjectAgentCandidate(model: ModelSpec(title: name, summary: "A box.", units: "mm", script: "# \(name)"),
                                      preview: design, printPreview: printing, colorChanges: colors), Folder(url: folder))
    }

    private func build(_ arguments: [String: Any], in session: ProjectAgentSession) async throws -> String {
        let result = try await session.call(name: "lad_build", arguments: arguments).result
        return try XCTUnwrap(result.metadata["artifactID"] as? String)
    }

    private func begin(in state: AppState) throws -> AgentTask {
        let id = UUID()
        try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: "agent", name: "Agent"), request: "Make a box")
        return (id, state.agentSnapshot())
    }

    private func commit(_ candidate: ProjectAgentCandidate, _ task: AgentTask, artifactID: String = "candidate", in state: AppState) throws -> UUID {
        defer { state.finishExternalAgentAudit(id: task.id, status: "completed") }
        return try state.commitExternalAgent(candidate, taskID: task.id, artifactID: artifactID,
                                             expectedStateToken: task.snapshot.stateToken, key: UUID().uuidString, snapshot: task.snapshot)
    }

    private func state(python: String?) throws -> AppState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-external-print-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory), python: python,
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences().defaults)
        state.newProject()
        addTeardownBlock { @MainActor in
            await state.prepareToQuit()
            try? FileManager.default.removeItem(at: directory)
            ProjectPackage.clearSessionCache()
        }
        return state
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out waiting until \(what).", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Counts the programs LAD's engines run in this process, from the requests
/// they put into their build folders.
private final class EngineBuildCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String: (script: String, print: Bool)] = [:]
    private var stopped = false

    init() {
        let root = FileManager.default.temporaryDirectory
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("LAD-build-") {
                    guard lock.withLock({ requests[name] == nil }),
                          let data = try? Data(contentsOf: root.appendingPathComponent(name + "/request.json")),
                          let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let script = request["script"] as? String else { continue }
                    lock.withLock { requests[name] = (script, request["print"] as? Bool ?? false) }
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    /// Builds of a program: of the design, and of its printing version.
    func count(of script: String) -> [Int] {
        lock.withLock { [false, true].map { print in requests.values.filter { $0.script == script && $0.print == print }.count } }
    }

    func stop() { lock.withLock { stopped = true } }
}
