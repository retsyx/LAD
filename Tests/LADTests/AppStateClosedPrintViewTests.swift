import Darwin
import XCTest
@testable import LAD

/// A design's 3D printing version is not built for nobody: closing the design
/// or quitting ends the build, and a design that stays open builds it again.
final class AppStateClosedPrintViewTests: XCTestCase {
    /// The printing version waits for a file beside the one it names its
    /// process in, so its build lasts as long as the test wants.
    private static let program = """
    result = cq.Workplane().box(2, 3, 4)
    if lad.print:
        import os, time
        os.chdir(os.environ["LAD_MODEL_OUTPUT"])
        with open("starting", "w") as file: file.write(str(os.getpid()))
        os.rename("starting", "printing")
        while not os.path.exists("finish"): time.sleep(0.02)
    """

    private struct Build {
        var folder: URL
        var process: pid_t
        var isRunning: Bool { Darwin.kill(process, 0) == 0 }
    }

    @MainActor
    func testAClosedDesignLeavesNoPrintingVersionBuildAndIsFreed() async throws {
        try requireEngine()
        weak var closed: AppState?
        let build = try await {
            let state = try design()
            closed = state
            let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults), id = UUID()
            coordinator.register(state, id: id, sourceURL: nil)
            state.printVersionView = true
            let build = try await startedBuild()
            coordinator.windowClosed(id)
            return build
        }()
        try await wait("The closed design's printing version is still being built.") { !build.isRunning }
        try await wait("The closed design is still in memory.") { closed == nil }
    }

    @MainActor
    func testADesignReplacedInItsWindowLeavesNoPrintingVersionBuild() async throws {
        try requireEngine()
        let state = try design()
        state.printVersionView = true
        let build = try await startedBuild()
        try await state.flushForReplacement()
        try await wait("The replaced design's printing version is still being built.") { !build.isRunning }
    }

    /// The build ends as soon as LAD starts to quit. The user cancels, and the
    /// design that still has a window builds it again; the closed one doesn't.
    @MainActor
    func testCancelingQuitBuildsThePrintingVersionOfAnOpenDesignAgain() async throws {
        try requireEngine()
        let open = try design(), unsaved = try design(savesIn: "missing-parent/LAD")
        var closed: AppState? = try design()
        weak let released = closed
        var builds = [Build]()
        let closing = AsyncStream<Void>.makeStream()
        let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults, closeSession: { [weak released] state in
            // Quitting starts while this one is still being saved.
            if state === released { for await _ in closing.stream { break } }
            await state.prepareToQuit()
        }, saveUnsavedProject: { _ in
            builds = await self.runningBuilds()
            return false
        })
        let closedID = UUID()
        coordinator.register(open, id: UUID(), sourceURL: nil)
        coordinator.register(unsaved, id: UUID(), sourceURL: nil)
        coordinator.register(try XCTUnwrap(closed), id: closedID, sourceURL: nil)
        // The closed design is read through `released`, so a failure does not keep it.
        let designs: [(String, () -> AppState?)] = [("The open design", { open }), ("The unsaved design", { unsaved }),
                                                    ("The closed design", { released })]
        open.printVersionView = true
        let first = try await startedBuild()
        closed?.printVersionView = true
        try await wait("The other printing version was not built.", designs: designs) { self.builds().count == 2 }
        coordinator.windowClosed(closedID)
        let quitting = Task { await coordinator.prepareToQuit() }
        try await wait("Quitting left a printing version being built.", designs: designs) { self.builds().isEmpty && !first.isRunning }
        XCTAssertNil(open.error)
        closing.continuation.yield()

        let quits = await quitting.value
        XCTAssertFalse(quits)
        XCTAssertEqual(builds.count, 0)
        XCTAssertTrue(open.isPreparingPrintView)
        let second = try await startedBuild()
        XCTAssertNotEqual(second.process, first.process)
        // Something may still hold the closed design, as the test does here.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(self.builds().count, 1)
        XCTAssertNotNil(closed)
        closed = nil
        try await wait("The closed design is still in memory.") { released == nil }
        try Data().write(to: second.folder.appendingPathComponent("finish"))
        try await wait("The printing version is not shown.") { !open.isPreparingPrintView }
        XCTAssertTrue(open.printVersionView)
        XCTAssertNil(open.error)
        XCTAssertEqual(try XCTUnwrap(open.displayedMesh).volume, 24, accuracy: 1e-9)
        XCTAssertNotNil(open.displayedMesh?.brepPath)
        XCTAssertNotEqual(open.displayedMesh?.brepPath, open.mesh?.brepPath)
    }

    /// A newer file read while a design closes can ask for its printing version.
    @MainActor
    func testAClosingDesignStartsNoPrintingVersionBuild() async throws {
        try requireEngine()
        let closing = try design(), open = try design()
        closing.cancelForClosing()
        closing.printVersionView = true
        // The closing design would have started first.
        try await Task.sleep(for: .milliseconds(500))
        open.printVersionView = true
        let build = try await startedBuild()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(builds().count, 1)
        try Data().write(to: build.folder.appendingPathComponent("finish"))
        try await wait("The printing version is not shown.") { !open.isPreparingPrintView }
        XCTAssertTrue(closing.isPreparingPrintView)

        closing.continueShowing()
        let second = try await startedBuild()
        // Going on again changes nothing.
        closing.continueShowing()
        XCTAssertEqual(builds().filter(\.isRunning).map(\.process), [second.process])
        closing.cancelForClosing()
        try await wait("The closed design's printing version is still being built.") { !second.isRunning }
    }

    /// Quitting also ends the build of a version just chosen. The user
    /// cancels, and the version is shown after all, unless they had stopped it.
    @MainActor
    func testCancelingQuitBuildsTheChosenVersionAgain() async throws {
        try requireEngine()
        for stops in [false, true] {
            let state = try design()
            let other = ProjectRevision(model: ModelSpec(title: "Box", summary: "Another box.", units: "mm", script: Self.program))
            state.revisions.append(other)
            state.selectRevision(other.id)
            XCTAssertTrue(state.isWorking)
            if stops { state.stopGeneration() }
            // As the windows' coordinator quits.
            state.setQuitting(true)
            state.cancelForClosing(preservingAssemblyMotion: true)
            await state.prepareToQuit()
            XCTAssertFalse(state.isWorking)
            XCTAssertNil(state.mesh)

            state.setQuitting(false)
            XCTAssertEqual(state.isWorking, !stops)
            try await wait("The version was not built.") { !state.isWorking }
            XCTAssertNil(state.error)
            XCTAssertEqual(state.selectedRevisionID, other.id)
            if stops { XCTAssertNil(state.mesh) }
            else { XCTAssertEqual(try XCTUnwrap(state.mesh).volume, 24, accuracy: 1e-9) }
            await state.prepareToQuit()
        }
    }

    // MARK: Fixture

    private func requireEngine() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build 3D printing versions.")
        }
        addTeardownBlock { for build in await self.runningBuilds() { Darwin.kill(build.process, SIGKILL) } }
    }

    @MainActor
    private func design(savesIn folder: String = "LAD") throws -> AppState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-closed-print-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        // Without Finder images: on CI, three designs' renders at once held
        // every one of Swift's threads, which builds need too.
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent(folder)),
                             thumbnailRenderer: { _, _ in throw CancellationError() }, geometryCache: nil,
                             defaults: TestPreferences().defaults)
        state.start(restoringRecent: false)
        state.newProjectWithSubmittedRequest()
        var preview = BoxPreview.make([[-1, -1.5, -2, 1, 1.5, 2]], path: directory.appendingPathComponent("model.step").path)
        preview.printVersion = true
        let model = ModelSpec(title: "Box", summary: "A box to print.", units: "mm", script: Self.program)
        let revision = ProjectRevision(model: model, preview: preview)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        return state
    }

    /// The printing versions being built. A build that ends takes its folder along.
    private func builds() -> [Build] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory,
                                                                    includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            (try? String(contentsOf: folder.appendingPathComponent("printing"), encoding: .utf8)).flatMap(pid_t.init)
                .map { Build(folder: folder, process: $0) }
        }
    }

    private func runningBuilds() async -> [Build] { builds().filter(\.isRunning) }

    @MainActor
    private func startedBuild() async throws -> Build {
        try await wait("The printing version was not built.") { self.builds().contains(where: \.isRunning) }
        return try XCTUnwrap(builds().first(where: \.isRunning))
    }

    /// A failure says what the designs, the build folders and the process's
    /// threads show, since a CI log is all there is of a run there.
    @MainActor
    private func wait(_ failure: String, designs: [(String, () -> AppState?)] = [], until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                // Before anything ends. The output keeps the stacks' lines.
                FileHandle.standardError.write(Data("Threads of the test process as it gave up:\n\(describeThreads())\n".utf8))
                let processors = "Active processors: \(ProcessInfo.processInfo.activeProcessorCount). The threads are in the test's output."
                throw LADError.message(([failure] + designs.map { describe($0, $1()) } + [describeBuildFolders(), processors]).joined(separator: "\n"))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func describe(_ name: String, _ state: AppState?) -> String {
        guard let state else { return "\(name): released" }
        return "\(name): printing version \(state.printVersionView ? "on" : "off")"
            + (state.isPreparingPrintView ? ", being prepared" : "") + (state.isWorking ? ", working" : "")
            + ", error: \(state.error ?? "none")"
    }

    /// Every thread of this process, by `sample`: the innermost frames of
    /// its busiest stack, alike threads once. Whether Swift's threads wait on
    /// something shows there. This thread waits for `sample` outside Swift's
    /// threads, and a file takes its report, so no full pipe can stop it.
    private func describeThreads() -> String {
        let folder = FileManager.default.temporaryDirectory
        let report = folder.appendingPathComponent("LAD-threads-\(UUID()).txt"), errors = folder.appendingPathComponent("LAD-threads-\(UUID()).log")
        defer { try? FileManager.default.removeItem(at: report); try? FileManager.default.removeItem(at: errors) }
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = [String(getpid()), "1", "-mayDie", "-file", report.path]
        sample.standardOutput = FileHandle.nullDevice
        sample.standardError = try? FileHandle(forWritingTo: errors)
        do { try sample.run() } catch { return "The threads could not be sampled: \(error.localizedDescription)" }
        sample.waitUntilExit()
        guard sample.terminationStatus == 0, let text = try? String(contentsOf: report, encoding: .utf8) else {
            let reason = ((try? String(contentsOf: errors, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "The threads could not be sampled: sample ended with \(sample.terminationStatus). \(reason.prefix(1_000))"
        }
        return Self.innermostStacks(in: text)
    }

    /// The threads of a `sample` report, each with the innermost `frames` of
    /// its busiest stack, outermost first. Alike threads are listed once.
    private static func innermostStacks(in report: String, frames: Int = 10) -> String {
        var threads: [(name: String, frames: [String])] = []
        var inGraph = false, depth = Int.max
        for line in report.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Call graph:") { inGraph = true; continue }
            guard inGraph else { continue }
            guard !line.allSatisfy(\.isWhitespace) else { break }
            // An indented count of samples, then a thread or a frame.
            let body = line.drop { " +!:|".contains($0) }, indent = line.count - body.count
            let text = body.drop(while: \.isNumber).trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Thread_") {
                let name = text.drop { !$0.isWhitespace && $0 != ":" }.trimmingCharacters(in: CharacterSet(charactersIn: " :"))
                threads.append((name.isEmpty ? "A thread" : name, []))
                depth = indent
            } else if indent > depth, !threads.isEmpty {
                // A frame's first callee is its busiest.
                depth = indent
                let frame = text.range(of: "  [0x").map { String(text[..<$0.lowerBound]) } ?? text
                threads[threads.count - 1].frames.append(String(frame.prefix(200)))
            } else { depth = Int.max }
        }
        guard !threads.isEmpty else { return "The sample report has no threads:\n\(report.prefix(2_000))" }
        var alike: [(stack: String, count: Int)] = []
        for thread in threads {
            let shown = thread.frames.suffix(frames)
            let stack = ([thread.name] + (shown.count < thread.frames.count ? ["    …"] : []) + shown.map { "    \($0)" }).joined(separator: "\n")
            if let index = alike.firstIndex(where: { $0.stack == stack }) { alike[index].count += 1 } else { alike.append((stack, 1)) }
        }
        return alike.map { $0.count == 1 ? $0.stack : "\($0.count) threads: \($0.stack)" }.joined(separator: "\n")
    }

    /// Each build folder's files and the end of its worker's log.
    private func describeBuildFolders() -> String {
        let folders = ((try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory,
                                                                     includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("LAD-build-") }
        guard !folders.isEmpty else { return "No build folders." }
        return folders.map { folder in
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            let log = (try? String(contentsOf: folder.appendingPathComponent("stderr.log"), encoding: .utf8))?.suffix(2_000) ?? ""
            return "\(folder.lastPathComponent): \(files.joined(separator: ", "))" + (log.isEmpty ? "" : "\n\(log)")
        }.joined(separator: "\n")
    }
}
