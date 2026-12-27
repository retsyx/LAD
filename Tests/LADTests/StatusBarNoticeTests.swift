import AppKit
import XCTest
@testable import LAD

/// The status bar says what LAD last did until the user starts something else.
@MainActor
final class StatusBarNoticeTests: XCTestCase {
    private static let exported = "STEP exported · Bracket.step"
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-notice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A design with two versions, the first shown after an export. It can't build or export anything.
    private func design() -> (state: AppState, other: UUID) {
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder.appendingPathComponent("autosaves")),
                             python: "/missing/python", geometryCache: nil, defaults: TestPreferences().defaults)
        state.newProjectWithSubmittedRequest()
        state.revisions = (1...2).map {
            ProjectRevision(model: .bracket, preview: BoxPreview.make([[0, 0, 0, 9, 9, Double($0)]], path: folder.appendingPathComponent("\($0)").path))
        }
        state.selectedRevisionID = state.revisions[0].id
        XCTAssertTrue(state.loadStoredRevision())
        state.notice = Self.exported
        addTeardownBlock { @MainActor in state.cancel(); state.newProject() }
        return (state, state.revisions[1].id)
    }

    private func finish(_ state: AppState) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while state.isWorking {
            guard ContinuousClock.now < deadline else { return XCTFail("The work did not end.") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testANoticeEndsWhenTheUserStartsSomethingElse() async throws {
        let target = folder.appendingPathComponent("Lid.step")
        let starts: [(name: String, activity: String, error: String?, start: (AppState, UUID) -> Void)] = [
            ("a rebuild", "Engine unavailable", "", { state, _ in state.rebuild() }),
            ("another version", "Ready", nil, { state, other in state.selectRevision(other) }),
            ("an export that fails", "Export needs attention", "Export failed. ", { state, _ in state.exportSTEP(to: target) }),
            ("an export that is refused", "Ready", "Export failed. ", { [folder] state, _ in state.exportSTEP(to: folder!) }),
        ]
        for (name, activity, error, start) in starts {
            let (state, other) = design()
            start(state, other)
            XCTAssertNil(state.notice, name)
            try await finish(state)
            XCTAssertNil(state.notice, name)
            XCTAssertEqual(state.activity, activity, name)
            if let error { XCTAssertTrue(try XCTUnwrap(state.error, name).hasPrefix(error), name) } else { XCTAssertNil(state.error, name) }
        }
    }

    func testANoticeOutlivesACanceledExportButNotOneTheDesignChangedUnder() throws {
        guard NSSavePanel.perform(NSSelectorFromString("savePanel")) != nil else { throw XCTSkip("Save panels are unavailable.") }
        let target = folder.appendingPathComponent("Lid.step"), updated = "Updated with changes made elsewhere"
        let (state, _) = design()
        state.runExportPanel = { _ in nil }
        state.exportSTEP()
        XCTAssertEqual(state.notice, Self.exported)

        for reported in [nil, updated] {
            let (state, other) = design()
            state.runExportPanel = { _ in
                if let reported { state.notice = reported }
                state.selectedRevisionID = other
                state.loadStoredRevision()
                return target
            }
            state.exportSTEP()
            XCTAssertTrue(try XCTUnwrap(state.error).contains("was not exported because the design changed"))
            XCTAssertEqual(state.notice, reported)
        }
    }

    func testTheStatusBarShowsWorkUnderWayAndThenTheNotice() async throws {
        let fixture = try await PromptWorkspaceFixture()
        defer { fixture.close() }
        let state = fixture.state
        /// The left end of the status bar, whose text is all that differs.
        func statusBar() async throws -> Data {
            await fixture.settle()
            let host = fixture.host, image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = image.pixelsWide / Int(host.bounds.width), width = 400 * scale * image.bitsPerPixel / 8
            return (image.pixelsHigh - 24 * scale..<image.pixelsHigh).reduce(into: Data()) { data, y in
                data.append(image.bitmapData! + y * image.bytesPerRow, count: width)
            }
        }
        let none = try await statusBar()
        state.notice = Self.exported
        let notice = try await statusBar()
        XCTAssertNotEqual(notice, none)
        state.notice = nil
        state.isWorking = true; state.activity = "Building solid geometry…"
        let progress = try await statusBar()
        XCTAssertNotEqual(progress, notice)

        state.notice = Self.exported
        var shown = try await statusBar()
        XCTAssertEqual(shown, progress, "Work under way shows its progress.")
        state.isWorking = false; state.activity = "Ready"
        shown = try await statusBar()
        XCTAssertEqual(shown, notice, "What was reported meanwhile shows once it ends.")
    }
}
