import AppKit
import SceneKit
import XCTest
@testable import LAD

final class ViewportPartsTests: XCTestCase {
    @MainActor
    func testOptionClickTogglesPartsIndependentlyAcrossProjectionAndDisplayModes() async throws {
        for projection in ViewportProjectionMode.allCases {
            for mode in [ViewportDisplayMode.edges, .wireframe] {
                let view = makeView()
                let preview = mesh()
                view.update(mesh: preview, mode: mode, grid: false, command: ViewportCommand(.top),
                            selectedSolids: [], hiddenSolids: [], projection: projection)
                try await waitForPreparation(view)
                var selections = [Set<Int>]()
                var featureChanges = 0
                var clearCount = 0
                view.onSelectionChanged = { selections.append($0) }
                view.onFeatureSelectionChanged = { _ in featureChanges += 1 }
                view.onDeselectAll = { clearCount += 1 }
                let points = [-2.0, 2.0].map { x in
                    let projected = view.projectPoint(SCNVector3(x, 0, 0))
                    return NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
                }
                for point in [points[0], points[1], points[0], points[0]] {
                    view.mouseDown(with: try optionClick(at: point))
                }
                XCTAssertEqual(selections, [[0], [0, 1], [1], [0, 1]],
                               "Option-click must toggle only the clicked part in \(mode.rawValue), \(projection.rawValue).")
                XCTAssertEqual(featureChanges, 0)

                let empty = NSPoint(x: 4, y: 4)
                view.mouseDown(with: try optionClick(at: empty))
                XCTAssertEqual(selections.count, 4, "An empty Option-click must preserve part selection.")
                view.mouseDown(with: try optionClick(at: empty, count: 2))
                XCTAssertEqual(selections.last, [])
                XCTAssertEqual(clearCount, 1)

                view.update(mesh: preview, mode: mode, grid: false, command: nil,
                            selectedSolids: [1], hiddenSolids: [0], projection: projection)
                view.mouseDown(with: try optionClick(at: points[0]))
                XCTAssertEqual(selections.count, 5, "A user-hidden part must not be selectable.")
            }
        }
    }

    @MainActor
    func testRightClickOffersSTEPExportOnlyOnSelectedWholeParts() async throws {
        let view = makeView()
        let preview = mesh()
        view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [0], hiddenSolids: [])
        try await waitForPreparation(view)

        var exported = [[Int]]()
        view.onExportSelectedPartsSTEP = { [weak view] in
            if let selection = view?.agentCaptureMetadata["selectedSolidIndices"] as? [Int] {
                exported.append(selection)
            }
        }
        view.canExport = true
        func stepItem(at point: NSPoint) throws -> NSMenuItem? {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            return view.menu(for: event)?.item(withTitle: "Export STEP…")
        }
        func point(forX x: Double) -> NSPoint {
            let projected = view.projectPoint(SCNVector3(x, 0, 0))
            return NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
        }
        let first = point(forX: -2), second = point(forX: 2)
        XCTAssertTrue(try XCTUnwrap(stepItem(at: first)).isEnabled)
        XCTAssertNil(try stepItem(at: second))
        XCTAssertNil(try stepItem(at: NSPoint(x: 4, y: 4)))
        view.canExport = false
        XCTAssertFalse(try XCTUnwrap(stepItem(at: first)).isEnabled)
        view.canExport = true

        view.update(mesh: preview, mode: .edges, grid: false, command: nil,
                    selectedSolids: [0, 1], hiddenSolids: [])
        let item = try XCTUnwrap(stepItem(at: second))
        _ = (item.target as? NSObject)?.perform(try XCTUnwrap(item.action))
        XCTAssertEqual(exported, [[0, 1]])
    }

    @MainActor
    func testRightClickHidesTheClickedPartTheSelectionOrTheOtherParts() async throws {
        let view = makeView()
        let preview = mesh()
        view.update(mesh: preview, mode: .edges, grid: false, command: ViewportCommand(.top),
                    selectedSolids: [], hiddenSolids: [])
        try await waitForPreparation(view)
        var hiddenParts = [Int](), keptParts = [Set<Int>](), hideSelected = 0, showAll = 0
        view.onHidePart = { hiddenParts.append($0) }
        view.onHideOthers = { keptParts.append($0) }
        view.onHideSelected = { hideSelected += 1 }
        view.onShowAll = { showAll += 1 }
        func point(forX x: Double) -> NSPoint {
            let projected = view.projectPoint(SCNVector3(x, 0, 0))
            return NSPoint(x: CGFloat(projected.x), y: CGFloat(projected.y))
        }
        let first = point(forX: -2), second = point(forX: 2), empty = NSPoint(x: 4, y: 4)
        func menu(at point: NSPoint, selected: Set<Int> = [], hidden: Set<Int> = []) throws -> NSMenu {
            view.update(mesh: preview, mode: .edges, grid: false, command: nil, selectedSolids: selected, hiddenSolids: hidden)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            let menu = try XCTUnwrap(view.menu(for: event))
            XCTAssertFalse(zip(menu.items, menu.items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })
            return menu
        }
        func visibility(_ menu: NSMenu) -> [String] {
            menu.items.filter { $0.title.hasPrefix("Hide") || $0.title == "Show All Parts" }
                .map { $0.title + ($0.isEnabled ? "" : " (disabled)") }
        }
        func perform(_ title: String, in menu: NSMenu) throws {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            _ = (item.target as? NSObject)?.perform(try XCTUnwrap(item.action), with: item)
        }

        // An unselected part stands for itself, even while another part is selected.
        var shown = try menu(at: first)
        XCTAssertEqual(visibility(shown), ["Hide Part", "Hide Other Parts"])
        try perform("Hide Part", in: shown)
        try perform("Hide Other Parts", in: shown)
        shown = try menu(at: second, selected: [0])
        XCTAssertEqual(visibility(shown), ["Hide Part", "Hide Other Parts"])
        try perform("Hide Part", in: shown)
        try perform("Hide Other Parts", in: shown)
        XCTAssertEqual(hiddenParts, [0, 1])
        XCTAssertEqual(keptParts, [[0], [1]])

        // A selected part also offers the selection, which it stands for.
        shown = try menu(at: first, selected: [0])
        XCTAssertEqual(visibility(shown), ["Hide Part", "Hide Selected Parts", "Hide Other Parts"])
        try perform("Hide Selected Parts", in: shown)
        try perform("Hide Other Parts", in: shown)
        XCTAssertEqual(hideSelected, 1)
        XCTAssertEqual(keptParts.last, [0])
        XCTAssertEqual(visibility(try menu(at: first, selected: [0, 1])),
                       ["Hide Part", "Hide Selected Parts", "Hide Other Parts (disabled)"])

        // Showing all parts is available wherever the click lands.
        shown = try menu(at: first, hidden: [1])
        XCTAssertEqual(visibility(shown), ["Hide Part", "Hide Other Parts (disabled)", "Show All Parts"])
        try perform("Show All Parts", in: shown)
        XCTAssertEqual(showAll, 1)
        XCTAssertEqual(visibility(try menu(at: empty)), [])
        XCTAssertEqual(visibility(try menu(at: empty, hidden: [1])), ["Show All Parts"])
        XCTAssertEqual(visibility(try menu(at: empty, selected: [0])), ["Hide Selected Parts", "Hide Other Parts"])
    }

    @MainActor
    func testOwnedEdgesHideTogetherWithTheirPartAndPreserveMultiselection() async throws {
        let view = makeView()
        var selectionChanges = 0
        view.onSelectionChanged = { _ in selectionChanges += 1 }
        view.update(mesh: mesh(), mode: .edges, grid: false, command: nil,
                    selectedSolids: [0, 1], hiddenSolids: [0])
        let first = try node("solid:0", in: view)
        let second = try node("solid:1", in: view)
        XCTAssertTrue(first.isHidden)
        XCTAssertFalse(second.isHidden)
        XCTAssertTrue(try node("edges:0", in: view).isHidden)
        XCTAssertFalse(try node("edges:1", in: view).isHidden)
        let edgeColor = try XCTUnwrap((node("edges:1", in: view).geometry?.firstMaterial?.diffuse.contents as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(edgeColor.redComponent, 0.1,
            "Selecting a part must leave ordinary interior edges dark; only its projected silhouette receives the highlight stroke.")
        let firstColor = try XCTUnwrap(first.geometry?.firstMaterial?.diffuse.contents as? NSColor)
        let secondColor = try XCTUnwrap(second.geometry?.firstMaterial?.diffuse.contents as? NSColor)
        XCTAssertEqual(firstColor, secondColor, "All selected parts receive the selection material.")

        view.update(mesh: mesh(), mode: .edges, grid: false, command: nil,
                    selectedSolids: [0, 1], hiddenSolids: [])
        XCTAssertFalse(first.isHidden)
        XCTAssertFalse(try node("edges:0", in: view).isHidden)
        XCTAssertTrue(try node("solid:0", in: view) === first, "Visibility changes preserve the installed geometry.")
        await Task.yield()
        XCTAssertEqual(selectionChanges, 0, "Installing a mesh must not clear the project-owned selection.")
    }

    @MainActor
    func testSolidWithoutEdgesShowsItsTrianglesInWireframe() throws {
        let view = makeView()
        view.update(mesh: mesh(owners: [0, 0, 0, 0]), mode: .wireframe, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        XCTAssertFalse(try node("edges:0", in: view).isHidden)
        XCTAssertTrue(try node("solid:0", in: view).isHidden)
        let withoutEdges = try node("solid:1", in: view)
        XCTAssertFalse(withoutEdges.isHidden)
        XCTAssertEqual(withoutEdges.geometry?.firstMaterial?.fillMode, .lines)

        view.update(mesh: mesh(owners: [0, 0, 0, 0]), mode: .wireframe, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [1])
        XCTAssertFalse(try node("edges:0", in: view).isHidden)
        XCTAssertTrue(withoutEdges.isHidden)
    }

    func testEdgesNeedValidOwners() throws {
        XCTAssertEqual(try XCTUnwrap(CADViewportPreparedMesh.prepare(mesh())).edges.keys.sorted(), [0, 1])
        for owners in [nil, [], [0], [0, 0, 1, 2], [0, 0, 1, -1]] as [[Int]?] {
            XCTAssertNil(try CADViewportPreparedMesh.prepare(mesh(owners: owners)), "\(String(describing: owners))")
        }
        var withoutEdges = mesh(owners: nil)
        withoutEdges.edges = []
        XCTAssertEqual(try XCTUnwrap(CADViewportPreparedMesh.prepare(withoutEdges)).edges.count, 0)
    }

    @MainActor
    func testWireframeRemainsVisibleWhenNoAnalyticEdgesExist() throws {
        let view = makeView()
        var preview = mesh(owners: nil)
        preview.edges = []
        view.update(mesh: preview, mode: .wireframe, grid: false, command: nil,
                    selectedSolids: [], hiddenSolids: [])
        XCTAssertFalse(try node("solid:0", in: view).isHidden)
        XCTAssertFalse(try node("solid:1", in: view).isHidden)
    }

    @MainActor
    private func makeView() -> CADSceneView {
        CADSceneView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
    }

    private func optionClick(at point: NSPoint, count: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: .option,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
    }

    @MainActor
    private func waitForPreparation(_ view: CADSceneView) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while view.isPreparingResources, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isPreparingResources)
        SCNTransaction.flush()
    }

    @MainActor
    private func node(_ name: String, in view: CADSceneView) throws -> SCNNode {
        try XCTUnwrap(view.scene.rootNode.childNode(withName: name, recursively: true))
    }

    private func mesh(owners: [Int]? = [0, 0, 1, 1]) -> PreviewMesh {
        PreviewMesh(vertices: [[-3, -1, 0], [-1, -1, 0], [-1, 1, 0], [-3, 1, 0],
                               [1, -1, 0], [3, -1, 0], [3, 1, 0], [1, 1, 0]],
                    triangles: [[0, 1, 2], [0, 2, 3], [4, 5, 6], [4, 6, 7]],
                    edges: [[-3, -1, 0, -1, -1, 0], [-1, -1, 0, -1, 1, 0],
                            [1, -1, 0, 3, -1, 0], [3, -1, 0, 3, 1, 0]],
                    bounds: [-3, -1, 0, 3, 1, 0], volume: 1, area: 8, solids: 2, faces: 2,
                    buildSeconds: 0, threads: 1, stepPath: "/tmp/viewport-parts-test.step",
                    triangleSolids: [0, 0, 1, 1], edgeSolids: owners)
    }
}
