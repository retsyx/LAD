import AppKit
import XCTest
@testable import LAD

/// A design can show in several windows. An external agent's task belongs to
/// the design, and goes on until the last of them closes.
@MainActor
final class ExternalAgentWindowTests: XCTestCase {
    func testATaskGoesOnInAnotherWindowUntilTheLastOneCloses() async throws {
        for replacing in [false, true] {
            let rig = try WindowRig()
            addTeardownBlock { await rig.close() }
            let state = try rig.addProject()
            let second = rig.show(state, size: NSSize(width: 320, height: 200)), first = rig.show(state, size: NSSize(width: 400, height: 300))
            let task = try await rig.begin(state)
            var shown = try await rig.call("lad_screenshot", task)
            XCTAssertEqual(shown["source"] as? String, "The user's viewport now")
            XCTAssertEqual(pixels(shown), image(of: NSSize(width: 400, height: 300), in: first))

            if replacing { try await rig.replace(first) } else { first.close() }
            shown = try await rig.call("lad_task_status", task)
            XCTAssertEqual(shown["status"] as? String, "running", "\(replacing)")
            shown = try await rig.call("lad_screenshot", task)
            XCTAssertEqual(shown["source"] as? String, "The user's viewport now")
            XCTAssertEqual(pixels(shown), image(of: NSSize(width: 320, height: 200), in: second), "\(replacing)")

            if replacing { try await rig.replace(second) } else { second.close() }
            XCTAssertEqual(state.taskAudits.map(\.status), ["canceled"], "\(replacing)")
            do { _ = try await rig.call("lad_task_status", task); XCTFail("Nothing shows the design.") }
            catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.unavailable.localizedDescription) }
        }
    }

    private func pixels(_ screenshot: [String: Any]) -> [Int] {
        [screenshot["width"] as? Int ?? 0, screenshot["height"] as? Int ?? 0]
    }

    /// The pixel size of a screenshot of a viewport this size in the window:
    /// its pixels on the screen, with a side shorter than lad_render accepts
    /// made long enough, as at 1x.
    private func image(of size: NSSize, in window: NSWindow) -> [Int] {
        let scale = Double(window.backingScaleFactor)
        let pixels = CADAgentRenderer.renderSize(width: Double(size.width) * scale, height: Double(size.height) * scale)
        return [pixels.width, pixels.height]
    }

    func testACallGoesOnWhenOneOfTheWindowsCloses() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to close a window during an external agent's build.")
        }
        let rig = try WindowRig()
        addTeardownBlock { await rig.close() }
        let state = try rig.addProject(python: nil, scripts: (1...2).map { "import time\ntime.sleep(1.5)\nresult = cq.Workplane('XY').box(1, 2, \($0))\n" })
        let second = rig.show(state), first = rig.show(state)
        let task = try await rig.begin(state)
        for (reference, window, goesOn) in [("v1", first, true), ("v2", second, false)] {
            let version = try await rig.call("lad_version", task, ["reference": reference]), program = try XCTUnwrap(version["programID"])
            let build = Task { try await rig.call("lad_build", task, ["programID": program, "title": "Box", "summary": "A box."]) }
            try await rig.waitUntil { state.taskAudits.first?.events.last?.status == "running" }
            try await Task.sleep(for: .milliseconds(200))
            window.close()
            do {
                let built = try await build.value
                XCTAssertTrue(goesOn)
                XCTAssertNotNil(built["artifactID"])
            } catch {
                XCTAssertFalse(goesOn, "\(error)")
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }

    func testPermissionQuestionsMoveToAnotherWindowOfTheirDesign() async throws {
        for replacing in [false, true] {
            let rig = try WindowRig()
            addTeardownBlock { await rig.close() }
            let state = try rig.addProject(), other = try rig.addProject()
            let foreign = rig.show(other), second = rig.show(state), first = rig.show(state)
            let task = try await rig.begin(state), foreignTask = try await rig.begin(other)
            // LAD's own request in the design asks in the same way.
            let own = try CADAgentTools(directory: rig.directory.appendingPathComponent("own"), python: "/usr/bin/true", threads: 1, current: nil,
                                        currentPreview: nil, engine: EngineService(), permissionController: rig.permissions, permissionProject: state.permissionProject)
            func ask(_ operation: String, _ call: @escaping @MainActor ([String: Any]) async throws -> [String: Any]) -> Task<Bool?, Error> {
                Task { try await call(["operation": operation, "reason": "To analyze it"])["allowed"] as? Bool }
            }
            let shown = ask("First") { try await rig.call("lad_request_permission", task, $0) }
            try await rig.waitUntil { rig.presenter.shown == ["First"] }
            XCTAssertTrue(rig.presenter.window === first)
            let waiting = ask("Own") { try await own.handle(name: "lad_request_permission", arguments: $0).metadata }
            let foreignQuestion = ask("Foreign") { try await rig.call("lad_request_permission", foreignTask, $0) }
            try await Task.sleep(for: .milliseconds(100))

            if replacing { try await rig.replace(first) } else { first.close() }
            XCTAssertEqual(rig.presenter.shown, ["First"], "The question is there once.")
            XCTAssertTrue(rig.presenter.window === second)
            for _ in 0..<3 {
                try await rig.waitUntil { rig.presenter.window != nil }
                let operation = rig.presenter.shown[0]
                XCTAssertTrue(rig.presenter.window === (operation == "Foreign" ? foreign : second), operation)
                rig.presenter.answer(operation != "Own")
            }
            let answers = try await [shown.value, waiting.value, foreignQuestion.value]
            XCTAssertEqual(answers, [true, false, true])

            // Questions asked later come there too, and end with the last window.
            let later = ask("Later") { try await own.handle(name: "lad_request_permission", arguments: $0).metadata }
            try await rig.waitUntil { rig.presenter.shown == ["Later"] }
            XCTAssertTrue(rig.presenter.window === second)
            second.close()
            XCTAssertEqual(rig.presenter.shown, [])
            do { _ = try await later.value; XCTFail("Nothing shows the design.") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
    }

    /// A window can open after its task began, as for a design the agent just created.
    func testATaskOlderThanItsWindowUsesItOnceItIsThere() async throws {
        let rig = try WindowRig()
        addTeardownBlock { await rig.close() }
        let state = try rig.addProject()
        rig.register(state)
        let task = try await rig.begin(state)
        do {
            _ = try await rig.call("lad_request_permission", task, ["operation": "Use a helper", "reason": "To analyze it"])
            XCTFail("There is no window to ask in.")
        } catch { XCTAssertEqual(error.localizedDescription, "Wait for this design's window to open before requesting an agent permission.") }
        let window = rig.show(state, size: NSSize(width: 400, height: 300))
        let shown = try await rig.call("lad_screenshot", task)
        XCTAssertEqual(shown["source"] as? String, "The user's viewport now")
        let asked = Task { try await rig.call("lad_request_permission", task, ["operation": "Use a helper", "reason": "To analyze it"]) }
        try await rig.waitUntil { rig.presenter.window === window }
        rig.presenter.answer(false)
        let denied = try await asked.value["allowed"] as? Bool
        XCTAssertEqual(denied, false)
    }
}

@MainActor
private final class WindowRig {
    let directory: URL
    let presenter = StandInPresenter()
    let permissions: AgentPermissionController
    let server: ExternalAgentServer
    private let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults)
    private let client: ExternalAgentClient
    private var states: [AppState] = []
    private var windows: [(window: NSWindow, id: UUID, anchor: ProjectWindowAnchor, session: ProjectWindowSession)] = []

    init() throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-agent-windows-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("own"), withIntermediateDirectories: true)
        permissions = AgentPermissionController(presenter: presenter)
        server = ExternalAgentServer(defaults: TestPreferences().defaults, coordinator: coordinator)
        client = try server.access.create(name: "Agent", capabilities: Set(ExternalAgentCapability.allCases)).client
    }

    func addProject(python: String? = "/usr/bin/true", scripts: [String] = ["result = cq.Solid.makeBox(2, 3, 4)\n"]) throws -> AppState {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent(UUID().uuidString, isDirectory: true)),
                             python: python, thumbnailRenderer: { _, _ in throw CancellationError() },
                             defaults: TestPreferences().defaults, permissionController: permissions)
        state.newProject()
        let corners = [[0.0, 0, 0], [2, 0, 0], [2, 3, 0], [0, 3, 0], [0, 0, 4], [2, 0, 4], [2, 3, 4], [0, 3, 4]]
        let faces = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7], [0, 1, 5], [0, 5, 4], [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]]
        let parts = [PartNode(id: "body", name: "Body", solidIndices: [0])]
        var preview = PreviewMesh(vertices: corners, triangles: faces, edges: [], bounds: [0, 0, 0, 2, 3, 4], volume: 24, area: 52,
                                  solids: 1, faces: 6, buildSeconds: 0, threads: 1, stepPath: "/temporary/box.step", parts: parts)
        preview.triangleSolids = Array(repeating: 0, count: 12)
        state.revisions = scripts.map {
            ProjectRevision(model: ModelSpec(title: "Box", summary: "A box.", units: "mm", script: $0), preview: preview, parts: parts)
        }
        state.selectedRevisionID = state.revisions.last?.id
        XCTAssertTrue(state.loadStoredRevision())
        states.append(state)
        return state
    }

    /// The design is open, and its window is still to come.
    func register(_ state: AppState) { coordinator.register(ProjectWindowSession(state: state), id: UUID(), sourceURL: nil) }

    /// A window used after the others, which never comes to the screen.
    func show(_ state: AppState, size: NSSize = NSSize(width: 400, height: 300)) -> NSWindow {
        let window = UnshownWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let id = UUID(), session = ProjectWindowSession(state: state), anchor = ProjectWindowAnchor()
        coordinator.register(session, id: id, sourceURL: nil)
        let viewport = CADSceneView(frame: NSRect(origin: .zero, size: size))
        window.contentView?.addSubview(viewport)
        window.contentView?.addSubview(anchor)
        anchor.configure(id: id, state: state, coordinator: coordinator)
        viewport.update(mesh: state.displayedMesh, mode: .shaded, grid: false, command: nil, selectedSolids: [], hiddenSolids: [])
        state.addViewport(viewport)
        coordinator.markActive(id)
        state.useViewport(in: window)
        windows.append((window, id, anchor, session))
        return window
    }

    /// Another design is dropped on the window.
    func replace(_ window: NSWindow) async throws {
        let shown = try XCTUnwrap(windows.first { $0.window === window }), former = shown.session.state
        let url = directory.appendingPathComponent("Dropped \(UUID().uuidString).lad")
        try ProjectStore.write(LADProject(messages: [], revisions: [], projectID: UUID(), projectName: "Dropped"), to: url)
        coordinator.replaceProject(at: url, in: shown.id)
        try await waitUntil { shown.session.state !== former }
        states.append(shown.session.state)
    }

    func begin(_ state: AppState) async throws -> [String: Any] {
        try await call("lad_task_begin", nil, ["projectID": state.projectDocumentID.uuidString, "request": "Inspect this design"])
    }

    func call(_ name: String, _ task: [String: Any]?, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
        var arguments = arguments
        arguments["taskID"] = task?["taskID"]
        let result = try await server.call(name: name, arguments: arguments, client: client)
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func waitUntil(line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out.", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() async {
        server.stop()
        for (window, _, anchor, _) in windows { anchor.disconnect(); window.close() }
        for state in states { await state.prepareToQuit() }
        try? FileManager.default.removeItem(at: directory)
        ProjectPackage.clearSessionCache()
    }
}

private final class UnshownWindow: NSWindow {
    override func makeKeyAndOrderFront(_ sender: Any?) {}
}

/// Holds the question on screen until the test answers it.
@MainActor
private final class StandInPresenter: AgentPermissionPresenting {
    private var questions: [(prompt: AgentPermissionPrompt, window: NSWindow?, id: UUID, answer: @MainActor (AgentPermissionPromptResponse) -> Void)] = []
    var shown: [String] { questions.map(\.prompt.operation) }
    var window: NSWindow? { questions.last?.window }

    func present(_ prompt: AgentPermissionPrompt, completion: @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> AgentPermissionPresentation {
        let id = UUID()
        questions.append((prompt, prompt.window, id, completion))
        return AgentPermissionPresentation { self.questions.removeAll { $0.id == id } }
    }

    func answer(_ allowed: Bool) { questions.last?.answer(.decision(allowed: allowed, remember: false)) }
}
