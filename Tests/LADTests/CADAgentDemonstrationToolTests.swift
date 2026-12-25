import AppKit
import XCTest
@testable import LAD

/// lad_demonstrate validates and resolves a demonstration once, when the
/// agent stages it, reports each step, draws one frame per step, and hands
/// the right staged demonstration to a successful response.
final class CADAgentDemonstrationToolTests: XCTestCase {
    @MainActor
    func testStagingResolvesReportsAndDrawsOneFramePerStep() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let caption = "The lid rides on the base."
        let result = try await tools.handle(name: "lad_demonstrate", arguments: [
            "title": "How the lid slides",
            "steps": [
                ["highlight": [["label": "Lid", "parts": ["lid"]]], "caption": caption],
                ["camera": ["view": "front", "zoom": 1.5], "section": ["point": [0, 0.5, 0], "normal": [0, 1, 0]],
                 "jointPositions": ["slide": 3], "transition": 2],
                ["jointPositions": ["slide": -2], "hide": ["lid"], "ghost": ["base"], "section": "off"]
            ] as [[String: Any]]])
        let metadata = result.metadata
        XCTAssertEqual(metadata["staged"] as? Bool, true)
        XCTAssertEqual(metadata["stepCount"] as? Int, 3)
        XCTAssertEqual(metadata["scriptedAspects"] as? [String], ["camera", "section", "pose", "visibility", "highlight"])
        let hold = ProjectDemonstration.defaultHold(caption: caption)
        XCTAssertEqual(try XCTUnwrap(metadata["duration"] as? Double), hold + (2 + 2) + (1 + 2), accuracy: 1e-9)
        let steps = try XCTUnwrap(metadata["steps"] as? [[String: Any]])
        XCTAssertEqual(steps.map { $0["applied"] as? [String] ?? [] },
                       [["highlight"], ["camera", "section", "pose"], ["section", "pose", "visibility"]])
        XCTAssertEqual(steps.map { $0["step"] as? Int }, [0, 1, 2])
        XCTAssertEqual(steps[0]["caption"] as? String, caption)
        XCTAssertEqual((steps[0]["jointPositions"] as? [String: Double])?["slide"], 0, "A scripted pose starts at the artifact's.")
        XCTAssertEqual((steps[1]["jointPositions"] as? [String: Double])?["slide"], 3)
        XCTAssertEqual((steps[2]["jointPositions"] as? [String: Double])?["slide"], -2)

        // One frame per step in a grid with a label strip under each.
        let tile = CADAgentContactSheet.tileSize(count: 3)
        let png = try XCTUnwrap(result.image?.data)
        let sheet = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(sheet.pixelsWide, 2 * tile.width)
        XCTAssertEqual(sheet.pixelsHigh, 2 * (tile.height + CADAgentContactSheet.labelHeight))
        XCTAssertEqual(metadata["path"] as? String, result.image?.path)

        // The staged demonstration is saved fully resolved.
        let staged = try XCTUnwrap(tools.demonstrations().first)
        XCTAssertEqual(staged.title, "How the lid slides")
        let lid = try XCTUnwrap(staged.steps[0].highlight?.first)
        XCTAssertEqual(lid.label, "Lid")
        XCTAssertEqual(lid.parts.map(\.partID), ["lid"])
        XCTAssertEqual(lid.parts.first?.solidIndex, 1)
        XCTAssertNotNil(lid.parts.first?.anchor?.volume, "Targets are recorded with anchors, like a request's selection.")
        // The step's pose slides the lid 3 mm along +X; its camera frames it there.
        let front = try CADAgentCamera(zoom: 1.5).resolved(view: "front", bounds: [-3, -2, -1, 6, 2, 1], width: 1_024,
                                                           height: 768, orthographic: false)
        assertCamera(staged.steps[1].camera, ProjectDemonstrationCamera(front.rig))
        XCTAssertEqual(staged.steps[0].camera, ProjectDemonstrationCamera.fittedIsometric(bounds: fixture.preview.bounds))
        XCTAssertEqual(staged.steps[1].section?.normal, [0, 1, 0])
        XCTAssertNil(staged.steps[2].section)
        XCTAssertEqual(staged.steps[2].hiddenPartIDs, [], "A highlighted part is never hidden.")
        XCTAssertEqual(staged.steps[2].ghostedPartIDs, ["base"])
    }

    @MainActor
    func testTheContactSheetIsDrawnAwayFromTheMainThread() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools(), sheets = SheetRecorder()
        tools.composeSheet = { try sheets.compose($0, $1, $2) }
        let result = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Slide", "steps": [
            ["caption": "The lid — “à la carte” 日本 👍", "highlight": [["parts": ["lid"]]]], ["jointPositions": ["slide": 3]]] as [[String: Any]]])
        let sheet = try XCTUnwrap(sheets.all.first)
        XCTAssertFalse(sheet.onMainThread)
        XCTAssertEqual(sheet.frames.map(\.label), ["Step 0 · The lid — “à la carte” 日本 👍", "Step 1"])
        // The main thread draws the very same picture.
        XCTAssertEqual(result.image?.data, try CADAgentContactSheet.compose(sheet.frames, tileWidth: sheet.width, tileHeight: sheet.height))
    }

    @MainActor
    func testACallThatEndsWhileItsContactSheetIsDrawnStagesNothing() async throws {
        for stopsTask in [false, true] {
            let fixture = try DemonstrationToolFixture()
            defer { fixture.remove() }
            let tools = try fixture.tools(), sheets = SheetRecorder(holding: "Held")
            tools.composeSheet = { try sheets.compose($0, $1, $2) }
            let call = Task { try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Held", "steps": [["caption": "Held"]]]) }
            try await waitUntil { sheets.isHolding }
            if stopsTask { tools.cancel() } else { call.cancel() }
            sheets.release()
            do {
                _ = try await call.value
                XCTFail("A call that ended returned a demonstration.")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            if !stopsTask { XCTAssertEqual(tools.demonstrations(), []) }
            let renders = fixture.directory.appendingPathComponent("renders")
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: renders.path)) ?? [], [])
        }
    }

    @MainActor
    func testADemonstrationStagedWhileAnothersSheetIsDrawnKeepsBothApart() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools(), sheets = SheetRecorder(holding: "First")
        tools.composeSheet = { try sheets.compose($0, $1, $2) }
        func stage(_ title: String) async throws -> CADAgentToolResult {
            try await tools.handle(name: "lad_demonstrate", arguments: ["id": title, "title": title, "steps": [["caption": title, "highlight": [["parts": ["lid"]]]]]])
        }
        let first = Task { try await stage("First") }
        try await waitUntil { sheets.isHolding }
        let second = try await stage("Second")
        XCTAssertEqual(tools.demonstrations().map(\.title), ["Second"])
        sheets.release()
        let results = [try await first.value, second]
        XCTAssertEqual(tools.demonstrations().map(\.title), ["Second", "First"])
        for (result, title) in zip(results, ["First", "Second"]) {
            XCTAssertEqual(result.metadata["title"] as? String, title)
            let sheet = try XCTUnwrap(sheets.all.first { $0.frames.map(\.label) == ["Step 0 · " + title] })
            XCTAssertEqual(result.image?.data, try CADAgentContactSheet.compose(sheet.frames, tileWidth: sheet.width, tileHeight: sheet.height))
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("The contact sheet was not drawn.") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    func testAStepsCameraFramesWhatItShowsAsLadRenderDoes() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let result = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Framed", "steps": [
            ["showOnly": ["lid"], "camera": ["view": "front"]],
            ["showOnly": ["base", "lid"], "explode": [["parts": ["lid"], "offset": [0, 0, 20]]], "camera": [String: Any]()],
            ["jointPositions": ["slide": 4], "explode": [Any](), "camera": ["zoom": 2]],
            ["camera": ["cameraPosition": [0, -30, 0], "cameraTarget": [0, 0, 0]], "showOnly": ["lid"]],
            ["showOnly": ["base"]]
        ] as [[String: Any]]])
        XCTAssertEqual(result.metadata["scriptedAspects"] as? [String], ["camera", "pose", "explode", "visibility"])
        let staged = try XCTUnwrap(tools.demonstrations().first)
        func fitted(_ bounds: [Double], view: String = "isometric", camera: CADAgentCamera = CADAgentCamera()) throws
            -> ProjectDemonstrationCamera {
            ProjectDemonstrationCamera(try camera.resolved(view: view, bounds: bounds, width: 1_024, height: 768, orthographic: false).rig)
        }
        XCTAssertEqual(staged.steps[0].camera, try fitted([1, -2, -1, 3, 2, 1], view: "front"), "The lid alone fills the view.")
        XCTAssertEqual(staged.steps[1].camera, try fitted([-3, -2, -1, 3, 2, 21]), "The fit follows the lid where the explode moves it.")
        assertCamera(staged.steps[2].camera, try fitted([-3, -2, -1, 7, 2, 1], camera: CADAgentCamera(zoom: 2)),
                     "Zoom is relative to the fit at the step's pose.")
        let exact = try XCTUnwrap(staged.steps[3].camera)
        XCTAssertEqual(exact.target, [0, 0, 0], "An explicit target and position keep their exact meaning.")
        XCTAssertEqual(exact.distance, 30, accuracy: 1e-9)
        XCTAssertEqual(exact.yaw, -.pi / 2, accuracy: 1e-12)
        XCTAssertEqual(staged.steps[4].camera, exact, "A step without a camera keeps the previous view.")

        // The same arguments frame the same view in lad_render, and the step renders with it.
        func view(_ arguments: [String: Any]) async throws -> (target: [Double], distance: Double) {
            var arguments = arguments
            arguments["projection"] = "perspective"
            let metadata = try await tools.handle(name: "lad_render", arguments: arguments).metadata
            return (try XCTUnwrap(metadata["cameraTarget"] as? [Double]), try XCTUnwrap(metadata["cameraDistance"] as? Double))
        }
        for (step, arguments) in [(0, ["view": "front", "solidIndices": [1]]),
                                  (2, ["jointPositions": ["slide": 4], "zoom": 2])] as [(Int, [String: Any])] {
            let camera = try XCTUnwrap(staged.steps[step].camera)
            for shown in [try await view(arguments), try await view(["demonstration": ["step": step]])] {
                for axis in 0..<3 { XCTAssertEqual(shown.target[axis], camera.target[axis], accuracy: 1e-9, "step \(step)") }
                XCTAssertEqual(shown.distance, camera.distance, accuracy: 1e-9, "step \(step)")
            }
        }
    }

    private func assertCamera(_ actual: ProjectDemonstrationCamera?, _ expected: ProjectDemonstrationCamera, _ message: String = "",
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { return XCTFail("No camera. \(message)", file: file, line: line) }
        for axis in 0..<3 { XCTAssertEqual(actual.target[axis], expected.target[axis], accuracy: 1e-9, message, file: file, line: line) }
        for (a, b) in [(actual.yaw, expected.yaw), (actual.elevation, expected.elevation), (actual.roll, expected.roll),
                       (actual.distance, expected.distance)] {
            XCTAssertEqual(a, b, accuracy: 1e-9, message, file: file, line: line)
        }
    }

    @MainActor
    func testInvalidStepsFailWithTheirIndexAndEmptyStepsClear() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let invalid: [([String: Any], String)] = [
            (["bogus": 1], "steps[0]"),
            (["hide": ["lid"], "showOnly": ["base"]], "not both"),
            (["caption": String(repeating: "x", count: 201)], "caption"),
            (["caption": "Two\nlines"], "caption"),
            (["camera": ["cameraPosition": [1, 2, 3], "yawDegrees": 3]], "camera"),
            (["camera": ["view": "sideways"]], "isometric"),
            (["jointPositions": ["nope": 1]], "nope"),
            (["jointPositions": ["slide": true]], "jointPositions"),
            (["drivingJoint": "slide"], "drivingJoint"),
            (["transition": 61], "transition"),
            (["hold": -1], "hold"),
            (["highlight": [["label": String(repeating: "L", count: 25), "parts": ["lid"]]]], "label"),
            (["highlight": [["parts": ["lid"], "color": "red"]]], "steps[0]"),
            (["highlight": [["features": [["kind": "face", "solidIndex": 0]]]]], "feature"),
            (["section": "on"], "section"),
            (["section": ["point": [0, 0, 0], "normal": [0, 0, 0]]], "normal")
        ]
        for (step, expected) in invalid {
            do {
                _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Invalid", "steps": [[:], step]])
                XCTFail("Accepted \(step)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected.replacingOccurrences(of: "steps[0]", with: "steps[1]")),
                              "\(step): \(error.localizedDescription)")
            }
        }
        for arguments in [["title": "", "steps": [[:]]], ["title": "Two\nlines", "steps": [[:]]], ["steps": [[:]]],
                          ["title": "Too long", "steps": Array(repeating: [String: Any](), count: 65)]] as [[String: Any]] {
            do { _ = try await tools.handle(name: "lad_demonstrate", arguments: arguments); XCTFail("Accepted \(arguments)") }
            catch {}
        }
        XCTAssertNil(tools.demonstrations().first, "Nothing invalid is staged.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("renders").path))

        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "First", "steps": [["caption": "One."]]])
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Second", "steps": [["caption": "Two."]]])
        XCTAssertEqual(tools.demonstrations().map(\.title), ["Second"], "A new call replaces the staged demonstration.")
        let cleared = try await tools.handle(name: "lad_demonstrate", arguments: ["steps": [] as [Any]])
        XCTAssertEqual(cleared.metadata["removed"] as? Bool, true)
        XCTAssertNil(cleared.image)
        XCTAssertEqual(tools.demonstrations(), [])
    }

    @MainActor
    func testAResponseHoldsUpToFiveDemonstrationsByID() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        func stage(_ id: String?, _ title: String, _ steps: [[String: Any]] = [["caption": "One."]]) async throws -> [String: Any] {
            var arguments: [String: Any] = ["title": title, "steps": steps]
            if let id { arguments["id"] = id }
            return try await tools.handle(name: "lad_demonstrate", arguments: arguments).metadata
        }
        func rejects(_ id: String?, _ title: String, steps: [[String: Any]] = [["caption": "One."]], expecting expected: String) async {
            do { _ = try await stage(id, title, steps); XCTFail("Staged \(title)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription) }
        }
        _ = try await stage(nil, "The lid")
        _ = try await stage("base", "The base")
        let third = try await stage("slide", "How it slides", [["jointPositions": ["slide": 3]], ["jointPositions": ["slide": 0]]])
        XCTAssertEqual(third["id"] as? String, "slide")
        let listed = try XCTUnwrap(third["demonstrations"] as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["title"] as? String }, ["The lid", "The base", "How it slides"],
                       "Each call returns the demonstrations now staged, in the order first staged.")
        XCTAssertEqual(listed.map { $0["id"] as? String }, [nil, "base", "slide"])
        XCTAssertEqual(listed.map { $0["stepCount"] as? Int }, [1, 1, 2])

        _ = try await stage("base", "The base, ghosted", [["ghost": ["base"]]])
        _ = try await stage(nil, "The lid again")
        XCTAssertEqual(tools.demonstrations().map(\.title), ["The lid again", "The base, ghosted", "How it slides"],
                       "The same id, or none again, replaces a demonstration in its place.")
        XCTAssertEqual(tools.demonstrations().map(\.id), [nil, "base", "slide"])

        // lad_render shows a step of the demonstration its id names.
        for (step, slide) in [(0, 3.0), (1, 0.0)] {
            let rendered = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["id": "slide", "step": step]])
            XCTAssertEqual((rendered.metadata["demonstration"] as? [String: Any])?["id"] as? String, "slide")
            XCTAssertEqual((rendered.metadata["jointPositions"] as? [String: Double])?["slide"], slide)
        }
        let plain = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 0]])
        XCTAssertNil((plain.metadata["demonstration"] as? [String: Any])?["id"], "Without an id it shows the default one.")
        for (arguments, expected) in [(["id": "gone", "step": 0], "No demonstration with id ‘gone’"),
                                      (["id": "not an id", "step": 0], "letters, digits"),
                                      (["step": 1], "steps 0 to 0")] as [([String: Any], String)] {
            do { _ = try await tools.handle(name: "lad_render", arguments: ["demonstration": arguments]); XCTFail("Rendered \(arguments)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription) }
        }

        // Titles differ within a response, at most five fit, and a flawed call changes nothing.
        let staged = tools.demonstrations()
        await rejects("other", " the LID again ", expecting: "already has this title")
        await rejects("base", "The base, ghosted", steps: [["hide": ["gone"]]], expecting: "‘gone’ in hide")
        await rejects("not an id", "Unnamed", expecting: "letters, digits")
        XCTAssertEqual(tools.demonstrations(), staged, "A rejected call keeps every staged demonstration.")
        _ = try await stage("four", "Four")
        _ = try await stage("five", "Five")
        await rejects("six", "Six", expecting: "at most 5 demonstrations")
        _ = try await stage("five", "Five again")
        XCTAssertEqual(tools.demonstrations().count, ProjectDemonstration.maximumPerResponse, "A full list still replaces.")

        // An empty steps list removes the one with that id; a later one goes last.
        let removed = try await tools.handle(name: "lad_demonstrate", arguments: ["id": "base", "steps": [] as [Any]]).metadata
        XCTAssertEqual(removed["removed"] as? Bool, true)
        XCTAssertEqual((removed["demonstrations"] as? [[String: Any]])?.count, 4)
        let absent = try await tools.handle(name: "lad_demonstrate", arguments: ["id": "base", "steps": [] as [Any]]).metadata
        XCTAssertEqual(absent["removed"] as? Bool, false)
        _ = try await stage("base", "The base")
        XCTAssertEqual(tools.demonstrations().map(\.id), [nil, "slide", "four", "five", "base"])
    }

    /// A response is saved in one record, which holds only so much.
    @MainActor
    func testDemonstrationsTooLargeToSaveTogetherAreRejectedWhenStaged() async throws {
        let fixture = try DemonstrationToolFixture(jointed: false, boxes: 450)
        defer { fixture.remove() }
        let tools = try fixture.tools()
        // The folder's 448 parts with their offsets take about 275 KB in every step.
        let explode: [String: Any] = ["explode": [["parts": ["boxes"], "offset": [0, 0, 5]]]]
        func stage(_ id: String, steps: Int) async throws {
            _ = try await tools.handle(name: "lad_demonstrate", arguments: [
                "id": id, "title": "Exploded \(id)", "steps": [explode] + Array(repeating: ["hold": 1], count: steps - 1)])
        }
        func refusal(_ id: String, steps: Int) async -> String {
            do { try await stage(id, steps: steps); XCTFail("Staged \(steps) steps"); return "" } catch { return error.localizedDescription }
        }
        let alone = await refusal("all", steps: 64)
        XCTAssertTrue(alone.hasPrefix("This demonstration takes 1"), alone)
        XCTAssertTrue(alone.contains("16.0 MB together") && alone.contains("Use fewer steps"), alone)
        XCTAssertFalse(alone.contains("Also staged"), alone)
        XCTAssertTrue(tools.demonstrations().isEmpty)

        try await stage("first", steps: 8)
        let second = await refusal("second", steps: 60)
        XCTAssertTrue(second.contains("Also staged: id ‘first’ “Exploded first”, ") && second.contains("empty steps list"), second)
        XCTAssertEqual(tools.demonstrations().map(\.id), ["first"])
        let bytes = try ProjectPackage.encodedBytes(tools.demonstrations())
        XCTAssertGreaterThan(bytes, 1_900_000)
        XCTAssertLessThan(bytes, ProjectDemonstration.maximumEncodedBytesPerResponse)
    }

    @MainActor
    func testAFlawedDemonstrationIsRejectedWholeAndKeepsTheStagedOne() async throws {
        let fixture = try DemonstrationToolFixture(coupled: true)
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let accepted: [[String: Any]] = [["jointPositions": ["slide": -4], "caption": "Back."], ["jointPositions": ["slide": 0.5]]]
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Staged", "steps": accepted])
        let staged = try XCTUnwrap(tools.demonstrations().first)
        let renders = fixture.directory.appendingPathComponent("renders").path
        let sheets = try FileManager.default.contentsOfDirectory(atPath: renders)
        let swing = "The position of Swing is outside its motion limits."
        let flawed: [([[String: Any]], String)] = [
            ([["caption": "One."], ["jointPositions": ["slide": 9]]],
             "steps[1]: the assembly cannot reach jointPositions {slide: 9}: The position of Travel is outside its motion limits."),
            ([["caption": "One."], ["jointPositions": ["slide": 2], "transition": 0]],
             "steps[1]: the assembly cannot reach jointPositions {slide: 2}: \(swing)"),
            ([["caption": "One."], ["jointPositions": ["swing": 1]]], "steps[1]: Swing follows Travel through a coupling."),
            ([["caption": "One."], ["jointPositions": ["nope": 1]]], "steps[1]: ‘nope’ is not a movable joint"),
            ([["jointPositions": ["slide": 4]]],
             "steps[0]: easing in from the design's own pose passes through a pose the assembly cannot reach"),
            ([["jointPositions": ["slide": -4], "transition": 0], ["jointPositions": ["slide": 4]]],
             "steps[1]: easing from the previous step's pose passes through a pose the assembly cannot reach"),
            ([["jointPositions": ["slide": -4]], ["jointPositions": ["slide": 4], "transition": 0]],
             "steps[0]: easing from the last step's pose when the demonstration plays again passes through"),
            ([["caption": "One."], ["hide": ["missing"]]], "steps[1]: ‘missing’ in hide is not a part or folder of this design."),
            ([["caption": "One."], ["showOnly": ["lid", "missing"]]], "steps[1]: ‘missing’ in showOnly"),
            ([["caption": "One."], ["ghost": ["missing"]]], "steps[1]: ‘missing’ in ghost"),
            ([["caption": "One."], ["explode": [["parts": ["lid"], "offset": [0, 0, 1]], ["parts": ["gone"], "offset": [0, 0, 1]]]]],
             "steps[1]: ‘gone’ in explode[1] is not a part or folder of this design."),
            ([["caption": "One."], ["highlight": [["parts": ["lid"]], ["label": "Gone", "parts": ["gone"]]]]],
             "steps[1]: ‘gone’ in highlight[1] is not a part or folder of this design."),
            ([["caption": "One."], ["highlight": [["features": [["kind": "face", "solidIndex": 1, "localIndex": 9]]]]]],
             "steps[1]: ‘face:1:9’ in highlight[0] is not a feature of this artifact."),
            ([["caption": "One."], ["highlight": [["label": "Nothing"]]]], "steps[1]: highlight[0] names no part or feature"),
            ([["caption": "One."], ["dimensions": [["between": ["base", "gone"]]]]], "steps[1]: ‘gone’ is not a part")
        ]
        for (steps, expected) in flawed {
            do {
                _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Flawed", "steps": steps])
                XCTFail("Staged \(steps)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), "\(steps): \(error.localizedDescription)")
            }
        }
        XCTAssertEqual(tools.demonstrations().first, staged, "A rejected call keeps the staged demonstration.")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: renders), sheets, "A rejected call draws nothing.")

        // Cuts never pass through the poses between.
        let cuts: [[String: Any]] = [["jointPositions": ["slide": -4], "transition": 0], ["jointPositions": ["slide": 4], "transition": 0]]
        let cut = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Cuts", "steps": cuts])
        XCTAssertEqual(cut.metadata["staged"] as? Bool, true)
        let reports = try XCTUnwrap(cut.metadata["steps"] as? [[String: Any]])
        let swings = reports.map { ($0["jointPositions"] as? [String: Double])?["swing"] ?? -1 }
        XCTAssertEqual(swings[0], 0)
        XCTAssertEqual(swings[1], 10.0 / 3, accuracy: 1e-9, "Swing follows the cam to the step's pose.")
        XCTAssertTrue(reports.allSatisfy { $0["unmapped"] == nil && $0["unreachablePose"] == nil })
    }

    @MainActor
    func testResponsesTakeTheDemonstrationStagedOnTheirDesign() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "On the current design",
                                                                        "steps": [["highlight": [["parts": ["base"]]]]]])
        let workspace = try CADAgentWorkspace(directory: fixture.directory)
        try workspace.write(Data(fixture.model.script.utf8), path: "candidate.py")
        let built = try await tools.handle(name: "lad_build", arguments: ["programPath": "candidate.py"])
        let candidate = try XCTUnwrap(built.metadata["artifactID"] as? String)
        XCTAssertNotEqual(candidate, "current")
        let staged = try await tools.handle(name: "lad_demonstrate", arguments: ["artifactID": candidate, "title": "On the candidate",
                                                                                 "steps": [["ghost": ["lid"]]]])
        let told = try XCTUnwrap(staged.metadata["nextStep"] as? String)
        XCTAssertTrue(told.contains("on the artifact whose artifactID it delivers, not on another build of the same program"), told)
        XCTAssertEqual(tools.demonstrations().first?.title, "On the current design", "An answer takes the one staged on current.")
        XCTAssertEqual(tools.demonstrations(on: candidate).first?.title, "On the candidate",
                       "A design response takes the one staged on the artifact it delivers.")
        let rebuilt = try await tools.handle(name: "lad_build", arguments: ["programPath": "candidate.py"])
        let other = try XCTUnwrap(rebuilt.metadata["artifactID"] as? String)
        XCTAssertNil(tools.demonstrations(on: other).first, "Another build of the same program has none of its own.")
        tools.cancel()
        XCTAssertNil(tools.demonstrations().first, "A canceled task saves nothing.")
        XCTAssertNil(tools.demonstrations(on: candidate).first)
    }

    func testOnlyLADsOwnAgentCanDemonstrate() throws {
        let native = try XCTUnwrap(try AgentToolCatalog.native()["lad_demonstrate"])
        XCTAssertTrue(native.host.nativeOnly)
        XCTAssertTrue(native.host.returnsImage)
        XCTAssertNil(try AgentToolCatalog.external()["lad_demonstrate"])
        XCTAssertEqual(try AgentToolCatalog.native().tools.filter(\.host.nativeOnly).map(\.name),
                       ["lad_demonstrate", "lad_attach_image", "lad_library", "lad_library_add", "lad_library_create_folder",
                        "lad_library_move", "lad_library_remove"])
        for name in ["lad_render", "lad_pick"] {
            let native = try XCTUnwrap(try AgentToolCatalog.native()[name])
            let external = try XCTUnwrap(try AgentToolCatalog.external()[name])
            XCTAssertNotNil((native.inputSchema["properties"] as? [String: Any])?["demonstration"], name)
            XCTAssertNil((external.inputSchema["properties"] as? [String: Any])?["demonstration"],
                         "External clients cannot stage a demonstration, so they never see its step argument.")
            XCTAssertFalse(external.description.contains("demonstration"), name)
            XCTAssertNotNil((external.inputSchema["properties"] as? [String: Any])?["highlight"], name)
        }
    }

    @MainActor
    func testExplodeDisplacesPartsInRendersOnly() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let result = try await tools.handle(name: "lad_demonstrate", arguments: [
            "title": "Apart", "steps": [["explode": [["parts": ["lid"], "offset": [0, 0, 4]]]], ["explode": [] as [Any]]]])
        XCTAssertEqual(result.metadata["scriptedAspects"] as? [String], ["explode"])
        let steps = try XCTUnwrap(result.metadata["steps"] as? [[String: Any]])
        XCTAssertEqual(steps[0]["applied"] as? [String], ["explode"])
        XCTAssertEqual(steps.map { $0["transition"] as? Double }, [1, 1])
        let staged = try XCTUnwrap(tools.demonstrations().first)
        XCTAssertEqual(staged.steps.map(\.explodeOffsets), [["lid": [0, 0, 4]], [:]])
        XCTAssertNil(staged.steps[0].jointPositions, "An explode leaves the pose alone.")

        func lid(_ metadata: [String: Any]) throws -> [Double] {
            let placements = try XCTUnwrap(metadata["solidTransforms"] as? [[String: Any]])
            return placements.first { $0["solid"] as? Int == 1 }?["matrix"] as? [Double] ?? AssemblyPose.identityTransform
        }
        let plain = try await tools.handle(name: "lad_render", arguments: [:])
        let built = try lid(plain.metadata)
        let rendered = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 0]])
        XCTAssertEqual((rendered.metadata["demonstration"] as? [String: Any])?["applied"] as? [String], ["explode"])
        XCTAssertEqual(rendered.metadata["explodedSolidIndices"] as? [Int], [1])
        XCTAssertEqual(try lid(rendered.metadata)[11], built[11] + 4, accuracy: 1e-12)
        let back = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1]])
        XCTAssertNil(back.metadata["explodedSolidIndices"])
        let again = try await tools.handle(name: "lad_render", arguments: [:])
        XCTAssertEqual(try lid(again.metadata), built, "The artifact's own placement never changes.")

        for (explode, expected) in [([["parts": ["lid"], "offset": [0, 4]]], "offset"), ([["parts": [] as [String], "offset": [0, 0, 4]]], "parts"),
                                    ([["parts": ["lid"], "offset": [0, 0, 4], "pose": 1]], "unsupported")] as [([[String: Any]], String)] {
            do {
                _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Invalid", "steps": [["explode": explode]]])
                XCTFail("Accepted \(explode)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), "\(explode): \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    func testDimensionsAreMeasuredByLADAndDrawnWithTheStep() async throws {
        let fixture = try DemonstrationToolFixture(jointed: false)
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let corners = fixture.corners.map { ["kind": "vertex", "solidIndex": $0.solidIndex, "localIndex": $0.localIndex] }
        let result = try await tools.handle(name: "lad_demonstrate", arguments: [
            "title": "The gap", "steps": [["hide": ["lid"], "dimensions": [["label": "Gap", "between": corners]]],
                                          ["caption": "Still there."], ["dimensions": [] as [Any]]]])
        XCTAssertEqual(result.metadata["scriptedAspects"] as? [String], ["visibility", "dimensions"],
                       "A design without joints keeps the user's pose.")
        let steps = try XCTUnwrap(result.metadata["steps"] as? [[String: Any]])
        let reported = try XCTUnwrap((steps[1]["dimensions"] as? [[String: Any]])?.first)
        XCTAssertEqual(try XCTUnwrap(reported["value"] as? Double), 2, accuracy: 1e-12, "LAD measures the value.")
        XCTAssertEqual(reported["between"] as? [String], ["vertex:0:0", "vertex:1:0"])
        XCTAssertEqual(reported["shows"] as? String, "Gap 2 mm")
        XCTAssertNil(steps[2]["dimensions"])
        let staged = try XCTUnwrap(tools.demonstrations().first)
        let dimension = try XCTUnwrap(staged.steps[0].dimensions?.first)
        XCTAssertEqual(dimension.from.point, [-1, -2, 1])
        XCTAssertEqual(dimension.to.point, [1, -2, 1])
        XCTAssertEqual(dimension.to.feature?.partID, "lid")
        XCTAssertEqual(staged.steps.map { $0.dimensions?.count }, [1, 1, 0])
        XCTAssertEqual(staged.steps[0].hiddenPartIDs, [], "A dimensioned part is never hidden.")

        let rendered = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1]])
        XCTAssertEqual((rendered.metadata["demonstration"] as? [String: Any])?["applied"] as? [String], ["dimensions", "visibility"])
        let drawn = try XCTUnwrap((rendered.metadata["dimensions"] as? [[String: Any]])?.first)
        XCTAssertEqual(drawn["shows"] as? String, "Gap 2 mm")
        XCTAssertEqual(drawn["solidIndices"] as? [Int], [0, 1])
        let plain = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 2]])
        XCTAssertNil(plain.metadata["dimensions"])

        let invalid: [([String: Any], String)] = [
            (["between": ["base"]], "two ends"),
            (["between": ["base", "gone"]], "gone"),
            (["between": ["base", ["kind": "vertex", "solidIndex": 1, "localIndex": 7]]], "vertex:1:7"),
            (["between": ["base", ["kind": "vertex", "solidIndex": 1, "localIndex": 0, "value": 3]]], "unsupported"),
            (["between": ["base", 4]], "part ID"),
            (["between": ["base", "base"]], "different"),
            (["between": ["base", "lid"], "value": 3], "unsupported"),
            (["between": ["base", "lid"], "label": String(repeating: "L", count: 25)], "label")
        ]
        for (dimension, expected) in invalid {
            do {
                _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Invalid", "steps": [["dimensions": [dimension]]]])
                XCTFail("Accepted \(dimension)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), "\(dimension): \(error.localizedDescription)")
            }
        }
        do {
            _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Crowded", "steps": [[
                "dimensions": Array(repeating: ["between": corners], count: ProjectDemonstrationDimension.maximumPerStep + 1)]]])
            XCTFail("Accepted too many dimensions")
        } catch {}
    }

    @MainActor
    func testDimensionsBetweenPartsAreMeasuredAtEachStepsPose() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-dimensions-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let program = """
        motion={'grounded':['base'],'connectors':[
            {'id':'base-rail','part':'base','origin':[0,0,0],'xAxis':[0,1,0],'zAxis':[1,0,0]},
            {'id':'slider-rail','part':'slider','origin':[0,0,0],'xAxis':[0,1,0],'zAxis':[1,0,0]}],
            'joints':[{'id':'slide','name':'Slide','type':'slider','parent':'base-rail','child':'slider-rail','limits':[0,20]}]}
        result=cq.Assembly(name='Slide',metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(10,10,10),name='Base',metadata={'lad_id':'base'})
        result.add(cq.Solid.makeBox(10,10,10).translate((15,0,0)),name='Slider',metadata={'lad_id':'slider'})
        """
        let model = ModelSpec(title: "Slide", summary: "A slider beside a block", units: "mm", script: program)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: model, currentPreview: preview, engine: engine)
        let result = try await tools.handle(name: "lad_demonstrate", arguments: [
            "title": "The slider opens the gap",
            "steps": [["dimensions": [["label": "Gap", "between": ["base", "slider"]]]],
                      ["jointPositions": ["slide": 4]]]])
        XCTAssertEqual(result.metadata["scriptedAspects"] as? [String], ["pose", "dimensions"],
                       "A dimension between two parts holds the pose it was measured at.")
        let steps = try XCTUnwrap(result.metadata["steps"] as? [[String: Any]])
        let values = try steps.map { try XCTUnwrap(($0["dimensions"] as? [[String: Any]])?.first?["value"] as? Double) }
        XCTAssertEqual(values[0], 5, accuracy: 1e-6)
        XCTAssertEqual(values[1], 9, accuracy: 1e-6, "Each step's dimension is measured at the pose it shows.")
        let staged = try XCTUnwrap(tools.demonstrations().first)
        let moved = try XCTUnwrap(staged.steps[1].dimensions?.first)
        XCTAssertEqual(moved.to.part?.partID, "slider")
        XCTAssertEqual(moved.to.point[0], 15, accuracy: 1e-6, "Closest points stay on their part, in its built coordinates.")
        XCTAssertEqual(moved.from.point[0], 10, accuracy: 1e-6)
        let rendered = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1]])
        XCTAssertEqual((rendered.metadata["dimensions"] as? [[String: Any]])?.first?["shows"] as? String, "Gap 9 mm")
        let overridden = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1],
                                                                                 "jointPositions": ["slide": 10]])
        XCTAssertNil(overridden.metadata["dimensions"], "A dimension is not drawn at a pose it was not measured at.")
    }
}

/// lad_render draws an agent highlight, a staged demonstration step, and
/// the demonstration a request view recorded.
final class CADAgentDemonstrationRenderTests: XCTestCase {
    @MainActor
    func testRenderDrawsAHighlightAndReportsWhatItCouldNotMap() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let base: [String: Any] = ["display": "shaded", "width": 320, "height": 256]
        let plain = try await tools.handle(name: "lad_render", arguments: base)
        XCTAssertNil(plain.metadata["highlight"])
        var arguments = base
        arguments["highlight"] = [["label": "Lid", "parts": ["lid", "gone"]], ["features": [["kind": "face", "solidIndex": 1, "localIndex": 0]]]]
        let shown = try await tools.handle(name: "lad_render", arguments: arguments)
        let groups = try XCTUnwrap(shown.metadata["highlight"] as? [[String: Any]])
        XCTAssertEqual(groups.map { $0["solidIndices"] as? [Int] }, [[1], []])
        XCTAssertEqual(groups.map { $0["label"] as? String }, ["Lid", nil])
        XCTAssertEqual(groups.last?["features"] as? [String], [fixture.lidFace.id])
        XCTAssertEqual(shown.metadata["highlightUnmapped"] as? [String: [String]], ["highlightParts": ["gone"]])
        XCTAssertGreaterThan(try difference(try XCTUnwrap(plain.image?.data), try XCTUnwrap(shown.image?.data)), 0.001)
        for invalid in [["highlight": "lid"], ["highlight": [["parts": ["lid"], "label": ""]]]] as [[String: Any]] {
            do { _ = try await tools.handle(name: "lad_render", arguments: invalid); XCTFail("Accepted \(invalid)") }
            catch { XCTAssertTrue(error.localizedDescription.contains("highlight"), error.localizedDescription) }
        }
    }

    @MainActor
    func testRenderShowsAStagedStepAndMomentsOfItsTransition() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        do {
            _ = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 0]])
            XCTFail("Rendered a step of nothing staged")
        } catch { XCTAssertTrue(error.localizedDescription.contains("lad_demonstrate"), error.localizedDescription) }
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Sliding", "steps": [
            ["highlight": [["parts": ["lid"]]], "caption": "The lid."],
            ["camera": ["view": "front"], "jointPositions": ["slide": 3], "ghost": ["base"], "transition": 2]
        ] as [[String: Any]]])
        let staged = try XCTUnwrap(tools.demonstrations().first)
        let arrived = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1], "width": 320, "height": 256])
        let report = try XCTUnwrap(arrived.metadata["demonstration"] as? [String: Any])
        XCTAssertEqual(report["step"] as? Int, 1)
        XCTAssertEqual(report["applied"] as? [String], ["camera", "highlight", "pose", "visibility"])
        XCTAssertEqual((arrived.metadata["jointPositions"] as? [String: Double])?["slide"], 3)
        XCTAssertEqual(arrived.metadata["ghostedSolidIndices"] as? [Int], [0])
        XCTAssertEqual((arrived.metadata["highlight"] as? [[String: Any]])?.first?["solidIndices"] as? [Int], [1])
        let expected = try XCTUnwrap(staged.steps[1].camera).rig()
        let position = try XCTUnwrap(arrived.metadata["cameraPosition"] as? [Double])
        for axis in 0..<3 { XCTAssertEqual(position[axis], expected.position[axis], accuracy: 1e-4) }

        let halfway = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1, "progress": 0.5],
                                                                             "width": 320, "height": 256])
        XCTAssertEqual(try XCTUnwrap((halfway.metadata["jointPositions"] as? [String: Double])?["slide"]), 1.5, accuracy: 1e-9,
                       "Joints ease between the steps' solved poses.")
        XCTAssertEqual((halfway.metadata["demonstration"] as? [String: Any])?["caption"] as? String, nil)
        let start = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 0, "progress": 0]])
        XCTAssertEqual((start.metadata["demonstration"] as? [String: Any])?["caption"] as? String, "The lid.")

        let overridden = try await tools.handle(name: "lad_render", arguments: ["demonstration": ["step": 1], "view": "top",
            "jointPositions": ["slide": -2], "width": 320, "height": 256])
        XCTAssertEqual((overridden.metadata["demonstration"] as? [String: Any])?["applied"] as? [String], ["highlight", "visibility"],
                       "Explicit arguments override the step's.")
        XCTAssertEqual((overridden.metadata["jointPositions"] as? [String: Double])?["slide"], -2)

        let view = ProjectRequestView(revisionID: UUID())
        try FileManager.default.createDirectory(at: fixture.directory.appendingPathComponent("view"), withIntermediateDirectories: true)
        let withView = try CADAgentTools(directory: fixture.directory.appendingPathComponent("view"), python: "/missing/python",
            threads: 1, current: fixture.model, currentPreview: fixture.preview, engine: EngineService(), requestViews: [view])
        let failures: [(CADAgentTools, [String: Any], String)] = [
            (tools, ["demonstration": ["step": 2]], "steps 0 to 1"),
            (tools, ["demonstration": ["step": 0, "progress": 2]], "progress"),
            (tools, ["demonstration": ["progress": 1]], "{id, step, progress}"),
            (tools, ["demonstration": ["step": 0, "speed": 1]], "unsupported"),
            (withView, ["demonstration": ["step": 0], "requestView": view.id.uuidString, "artifactID": "current"], "not both")
        ]
        for (target, arguments, expected) in failures {
            do { _ = try await target.handle(name: "lad_render", arguments: arguments); XCTFail("Accepted \(arguments)") }
            catch { XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription) }
        }
    }

    @MainActor
    func testRequestViewsReproduceTheDemonstrationShownWhenTheyWereMade() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, parts: fixture.parts)
        let lid = ProjectSelectedPart(partID: "lid", name: "Lid", path: ["Lid"], solidIndex: 1)
        let face = ProjectSelectedFeature(id: fixture.lidFace, partID: "lid", partName: "Lid", partPath: ["Lid"],
                                          anchor: ProjectSelectionAnchor(geometryType: "PLANE"))
        let shown = ProjectRequestDemonstration(responseMessageID: UUID(), step: 2,
            highlight: [ProjectDemonstrationHighlightGroup(label: "Lid", parts: [lid], features: [face])], ghostedPartIDs: ["base"])
        let viewport = ProjectRequestViewport(width: 320, height: 256, scale: 1, display: .shaded, grid: false, orthographic: true,
                                              target: [0, 0, 0], yaw: -0.8, elevation: 0.6, roll: 0, distance: 30)
        var view = ProjectRequestView(revisionID: revision.id, viewport: viewport)
        view.demonstration = shown
        // The same request view, made on an older version with other geometry.
        let older = ProjectRevision(model: ModelSpec(title: "Older", summary: "", units: "mm", script: "result = None"),
                                    parts: fixture.parts)
        var olderView = ProjectRequestView(revisionID: older.id, viewport: viewport)
        olderView.demonstration = shown
        let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
            currentPreview: fixture.preview, engine: EngineService(), requestViews: [view, olderView],
            versions: ProjectVersionContext(revisions: [revision, older], selectedRevisionID: revision.id),
            partLayout: PartLayout(nodes: fixture.parts))

        let screenshot = try await tools.handle(name: "lad_screenshot", arguments: ["requestView": view.id.uuidString])
        let report = try XCTUnwrap(screenshot.metadata["requestView"] as? [String: Any])
        XCTAssertTrue((report["applied"] as? [String] ?? []).contains("demonstration"))
        XCTAssertEqual((report["demonstration"] as? [String: Any])?["step"] as? Int, 2)
        let groups = try XCTUnwrap(screenshot.metadata["highlight"] as? [[String: Any]])
        XCTAssertEqual(groups.first?["solidIndices"] as? [Int], [1])
        XCTAssertEqual(groups.first?["features"] as? [String], [fixture.lidFace.id])
        XCTAssertEqual(screenshot.metadata["ghostedSolidIndices"] as? [Int], [0])
        let omitted = try await tools.handle(name: "lad_render", arguments: ["requestView": view.id.uuidString,
            "artifactID": "current", "omit": ["demonstration"]])
        XCTAssertNil(omitted.metadata["highlight"])
        XCTAssertGreaterThan(try difference(try XCTUnwrap(screenshot.image?.data), try XCTUnwrap(omitted.image?.data)), 0.001)

        let mapped = try await tools.handle(name: "lad_render", arguments: ["requestView": olderView.id.uuidString,
                                                                            "artifactID": "current"])
        let mappedReport = try XCTUnwrap(mapped.metadata["requestView"] as? [String: Any])
        XCTAssertEqual(mappedReport["unmapped"] as? [String: [String]], ["demonstrationFeatures": [fixture.lidFace.id]],
                       "Other geometry keeps highlighted parts by stable ID, but not features.")
        XCTAssertEqual((mapped.metadata["highlight"] as? [[String: Any]])?.first?["solidIndices"] as? [Int], [1])
        XCTAssertEqual((mapped.metadata["highlight"] as? [[String: Any]])?.first?["features"] as? [String], [])
    }

    @MainActor
    func testACutEntersAndLeavesWithoutCuttingPartsAStepMovesAway() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        // Built, the lid ends at 3 along X. Its slide and explode take it from 4.5 to 6.5.
        let apart: [String: Any] = ["camera": ["view": "front"], "jointPositions": ["slide": 2],
                                    "explode": [["parts": ["lid"], "offset": [1.5, 0, 0]]], "transition": 0]
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Cut", "steps": [
            apart, ["section": ["point": [-2, 0, 0], "normal": [1, 0, 0]], "transition": 1], ["section": "off", "transition": 1]] as [[String: Any]]])
        func image(_ step: Int, _ progress: Double = 1) async throws -> Data {
            let result = try await tools.handle(name: "lad_render", arguments: [
                "demonstration": ["step": step, "progress": progress], "display": "shaded", "width": 480, "height": 256])
            return try XCTUnwrap(result.image?.data)
        }
        let whole = try await image(0), cut = try await image(1)
        XCTAssertGreaterThan(try difference(whole, cut), 0.01, "The cut takes the lid and half of the base away.")
        let entering = try await image(1, 0), leaving = try await image(2, 0.9999)
        XCTAssertLessThan(try difference(whole, entering), 1e-4, "Nothing is cut yet as the slide starts.")
        XCTAssertLessThan(try difference(whole, leaving), 1e-4, "Nothing is cut any more as it ends.")
    }

    /// A tall image shows what a tall viewport does.
    @MainActor
    func testATallImageFitsWhatAStepShows() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        _ = try await tools.handle(name: "lad_demonstrate", arguments: ["title": "Front", "steps": [["camera": ["view": "front"]]]])
        let base: [String: Any] = ["demonstration": ["step": 0], "display": "shaded"]
        let wide = try await tools.handle(name: "lad_render", arguments: base.merging(["width": 800, "height": 600]) { $1 })
        let tall = try await tools.handle(name: "lad_render", arguments: base.merging(["width": 256, "height": 768]) { $1 })
        let half = 19 * Double.pi / 180
        let near = try XCTUnwrap(wide.metadata["cameraDistance"] as? Double), far = try XCTUnwrap(tall.metadata["cameraDistance"] as? Double)
        XCTAssertEqual(far, near * sin(half) / sin(atan(tan(half) / 3)), accuracy: 1e-9)
        let image = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(tall.image?.data)))
        XCTAssertEqual(image.pixelsWide, 256)
        // The boxes stand clear of both sides.
        for x in [0, 255] {
            let drawn = (0..<image.pixelsHigh).filter { (image.colorAt(x: x, y: $0)?.usingColorSpace(.sRGB)?.greenComponent ?? 1) > 0.2 }
            XCTAssertEqual(drawn, [], "column \(x)")
        }
    }

    /// The mean absolute difference of two equally sized images' sRGB channels.
    private func difference(_ first: Data, _ second: Data) throws -> Double {
        let a = try XCTUnwrap(NSBitmapImageRep(data: first)), b = try XCTUnwrap(NSBitmapImageRep(data: second))
        var total = 0.0, count = 0.0
        for y in stride(from: 0, to: min(a.pixelsHigh, b.pixelsHigh), by: 2) {
            for x in stride(from: 0, to: min(a.pixelsWide, b.pixelsWide), by: 2) {
                let p = try XCTUnwrap(a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let q = try XCTUnwrap(b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                total += abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent)
                    + abs(p.blueComponent - q.blueComponent)
                count += 3
            }
        }
        return total / count
    }
}

/// lad_pick finds what a click on a lad_render image would pick.
final class CADAgentPickToolTests: XCTestCase {
    @MainActor
    func testPicksReportThePartFeatureAndSurfaceUnderEachImagePoint() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let view: [String: Any] = ["view": "top", "projection": "isometric", "width": 320, "height": 256, "asBuilt": true]
        let rig = try CADAgentCamera().resolved(view: "top", bounds: fixture.preview.bounds, width: 320, height: 256,
                                                orthographic: true).rig
        // Image pixels from the top-left corner.
        func pixel(_ point: SIMD3<Double>) -> [Double] {
            let projected = rig.project(point, width: 320, height: 256)
            return [projected.x, 256 - projected.y]
        }
        var arguments = view
        arguments["points"] = [pixel(SIMD3(-2, 0, 1)), pixel(SIMD3(2, 0.5, 1)), [2, 2]]
        let result = try await tools.handle(name: "lad_pick", arguments: arguments)
        XCTAssertNil(result.image)
        let picks = try XCTUnwrap(result.metadata["picks"] as? [[String: Any]])
        XCTAssertEqual(picks.map { $0["hit"] as? Bool }, [true, true, false])
        XCTAssertEqual((picks[0]["part"] as? [String: Any])?["partID"] as? String, "base")
        XCTAssertEqual((picks[0]["part"] as? [String: Any])?["solidIndex"] as? Int, 0)
        XCTAssertNotNil((picks[0]["part"] as? [String: Any])?["anchor"])
        let lid = try XCTUnwrap(picks[1]["part"] as? [String: Any])
        XCTAssertEqual(lid["partID"] as? String, "lid")
        let face = try XCTUnwrap(picks[1]["feature"] as? [String: Any])
        XCTAssertEqual(face["id"] as? String, fixture.lidFace.id)
        XCTAssertEqual(face["partID"] as? String, "lid")
        XCTAssertEqual((face["anchor"] as? [String: Any])?["geometryType"] as? String, "PLANE")
        let surface = try XCTUnwrap(picks[1]["surfacePoint"] as? [Double])
        XCTAssertEqual(surface[2], 1, accuracy: 1e-3, "The top face is at z = 1.")
        XCTAssertEqual(surface[0], 2, accuracy: 0.05)
        XCTAssertNil(picks[2]["part"])
        XCTAssertEqual(result.metadata["view"] as? String, "top")
        XCTAssertNotNil(result.metadata["cameraPosition"])

        // Hidden parts are never picked; the ray finds what the image shows.
        arguments["solidIndices"] = [1]
        let hidden = try await tools.handle(name: "lad_pick", arguments: arguments)
        XCTAssertNil(((hidden.metadata["picks"] as? [[String: Any]])?.first)?["part"])

        let invalid: [[String: Any]] = [view, view.merging(["points": []]) { $1 }, view.merging(["points": [[1]]]) { $1 },
                                        view.merging(["points": [[1, true]]]) { $1 }, view.merging(["points": [[400, 1]]]) { $1 },
                                        view.merging(["points": Array(repeating: [1, 1], count: 65)]) { $1 }]
        for arguments in invalid {
            do { _ = try await tools.handle(name: "lad_pick", arguments: arguments); XCTFail("Accepted \(arguments)") }
            catch { XCTAssertTrue(error.localizedDescription.contains("point"), error.localizedDescription) }
        }
        XCTAssertNotNil(try AgentToolCatalog.external()["lad_pick"], "External clients can pick too.")
    }

    /// The outermost pixels show the design like all others, and a point can
    /// name one by its number, its middle or the image's own edge.
    @MainActor
    func testEveryPixelAtTheEdgesOfAnImageIsPicked() async throws {
        let fixture = try DemonstrationToolFixture()
        defer { fixture.remove() }
        // A wall across the whole image, whose front is at y = -5.
        let wall = BoxPreview.make([[-900, -5, -900, 900, 5, 900]], path: "/session/wall")
        let revision = ProjectRevision(model: fixture.model, preview: wall)
        let front = 2, width = 400.0, height = 300.0
        for (scale, orthographic) in [(1.0, true), (2, true), (1, false), (2, false)] {
            // 300 pt show 60 mm of the front from top to bottom, around x = 10 and z = 20.
            let distance = 30 / CameraRig().tangent
            let view = ProjectRequestView(revisionID: revision.id, viewport: ProjectRequestViewport(width: width, height: height,
                scale: scale, display: .shaded, grid: false, orthographic: orthographic, target: [10, -5, 20], yaw: -.pi / 2,
                elevation: 0, roll: 0, distance: distance))
            let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
                currentPreview: wall, engine: EngineService(), requestViews: [view],
                versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: revision.id))
            let columns = width * scale, rows = height * scale, pixel = 60 / rows
            let across = [0, 0.5, 1, columns / 2, columns - 1, columns - 0.5, columns]
            let down = [0, 0.5, 1, rows / 2, rows - 1, rows - 0.5, rows]
            let points = down.flatMap { y in across.map { x in [x, y] } }
            let result = try await tools.handle(name: "lad_pick", arguments: ["requestView": view.id.uuidString, "artifactID": "current",
                                                                              "points": points])
            let picks = try XCTUnwrap(result.metadata["picks"] as? [[String: Any]])
            XCTAssertEqual(picks.count, points.count)
            for (point, pick) in zip(points, picks) {
                let name = "\(point) at scale \(scale), \(orthographic ? "parallel" : "perspective")"
                XCTAssertEqual(pick["point"] as? [Double], point, name)
                XCTAssertEqual((pick["part"] as? [String: Any])?["solidIndex"] as? Int, 0, name)
                XCTAssertEqual((pick["feature"] as? [String: Any])?["localIndex"] as? Int, front, name)
                guard let surface = pick["surfacePoint"] as? [Double] else { XCTFail("No surface: \(name)"); continue }
                // The edge of the image is the edge of its last pixel, which the middle stands for.
                let x = min(max(point[0], 0.5), columns - 0.5), y = min(max(point[1], 0.5), rows - 0.5)
                XCTAssertEqual(surface[0], 10 + (x - columns / 2) * pixel, accuracy: pixel / 50, name)
                XCTAssertEqual(surface[1], -5, accuracy: 1e-3, name)
                XCTAssertEqual(surface[2], 20 + (rows / 2 - y) * pixel, accuracy: pixel / 50, name)
            }
        }

        // An image of a camera of its own.
        let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
            currentPreview: wall, engine: EngineService())
        let points = [0, 1, 255, 256].flatMap { y in [0, 1, 319, 320].map { x in [x, y] } }
        let result = try await tools.handle(name: "lad_pick", arguments: ["view": "front", "zoom": 20, "width": 320, "height": 256,
                                                                          "points": points])
        for (point, pick) in zip(points, try XCTUnwrap(result.metadata["picks"] as? [[String: Any]])) {
            XCTAssertEqual((pick["part"] as? [String: Any])?["solidIndex"] as? Int, 0, "\(point)")
            XCTAssertEqual((pick["feature"] as? [String: Any])?["localIndex"] as? Int, front, "\(point)")
            XCTAssertNotNil(pick["surfacePoint"], "\(point)")
        }
    }

    /// A parallel projection's zoom magnifies the image; vertices and edges
    /// are picked where the magnified image shows them.
    @MainActor
    func testPicksVerticesWhereAZoomedParallelImageShowsThem() async throws {
        let fixture = try DemonstrationToolFixture(jointed: false)
        defer { fixture.remove() }
        let tools = try fixture.tools()
        let corner = SIMD3(1.0, -2, 1)
        for projection in ["isometric", "perspective"] {
            var fitted = try CADAgentCamera().resolved(view: "top", bounds: fixture.preview.bounds, width: 320, height: 256,
                                                       orthographic: projection == "isometric").rig
            let distance = fitted.distance
            func pixel(zoom: Double) -> [Double] {
                fitted.distance = distance / zoom
                let projected = fitted.project(corner, width: 320, height: 256)
                return [projected.x, 256 - projected.y]
            }
            for zoom in [0.5, 1, 1.5, 2] where (0..<256).contains(pixel(zoom: zoom)[1]) {
                // Where this image shows the corner, and where the others do.
                let others = [0.5, 1, 1.5, 2].filter { $0 != zoom && (0..<256).contains(pixel(zoom: $0)[1]) }
                let result = try await tools.handle(name: "lad_pick", arguments: [
                    "view": "top", "projection": projection, "zoom": zoom, "width": 320, "height": 256,
                    "points": ([zoom] + others).map { pixel(zoom: $0) }])
                let picks = try XCTUnwrap(result.metadata["picks"] as? [[String: Any]])
                let features = picks.map { ($0["feature"] as? [String: Any])?["id"] as? String }
                XCTAssertEqual(features[0], fixture.corners[1].id, "\(projection) at zoom \(zoom)")
                XCTAssertFalse(features.dropFirst().contains(fixture.corners[1].id), "\(projection) at zoom \(zoom): \(features)")
            }
        }
    }
}

/// A successful response saves the demonstration staged during its turn,
/// bound to the version it ended on.
final class AppStateDemonstrationCommitTests: XCTestCase {
    @MainActor
    func testAnAnswerSavesItsDemonstrationOnTheUnchangedVersion() async throws {
        let (state, source, fixture) = try await respond(status: "message")
        defer { fixture.remove() }
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "response")
        XCTAssertEqual(state.revisions.map(\.id), [source])
        let demonstration = try XCTUnwrap(response.demonstrations?.first)
        XCTAssertEqual(demonstration.revisionID, source)
        XCTAssertEqual(demonstration.title, "The lid")
        XCTAssertEqual(demonstration.steps.first?.highlight?.first?.parts.map(\.partID), ["lid"])
        XCTAssertTrue(state.canShowDemonstration(responseMessageID: response.id))
        await state.prepareToQuit()
    }

    @MainActor
    func testADesignResponseSavesItsDemonstrationOnTheNewVersion() async throws {
        let (state, source, fixture) = try await respond(status: "ready")
        defer { fixture.remove() }
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "final_answer")
        XCTAssertEqual(state.revisions.count, 2)
        let made = try XCTUnwrap(state.revisions.last?.id)
        XCTAssertNotEqual(made, source)
        XCTAssertEqual(response.demonstrations?.first?.revisionID, made)
        XCTAssertEqual(state.revisions.last?.responseMessageID, response.id)
        XCTAssertNil(state.messages.first { $0.phase == "commentary" }?.demonstrations)
        await state.prepareToQuit()
    }

    @MainActor
    func testAResponseSavesEveryDemonstrationStagedOnItsDesignInOrder() async throws {
        for status in ["message", "ready"] {
            let (state, source, fixture) = try await respond(status: status, several: true)
            defer { fixture.remove() }
            let response = try XCTUnwrap(state.messages.last)
            let demonstrations = try XCTUnwrap(response.demonstrations)
            XCTAssertEqual(demonstrations.map(\.title), ["The lid", "The base"], status)
            XCTAssertEqual(demonstrations.map(\.id), [nil, "base"], status)
            let version = status == "ready" ? try XCTUnwrap(state.revisions.last?.id) : source
            XCTAssertEqual(demonstrations.map(\.revisionID), [version, version], "Each is bound to the version the response ended on.")
            await state.prepareToQuit()
        }
    }

    @MainActor
    func testARejectedDemonstrationNeverReachesTheResponse() async throws {
        let (state, _, fixture) = try await respond(status: "message", rejected: .afterStaging)
        defer { fixture.remove() }
        let response = try XCTUnwrap(state.messages.last)
        XCTAssertEqual(response.phase, "response")
        XCTAssertEqual(response.demonstrations?.first?.title, "The lid", "The rejected call left the staged demonstration as it was.")
        XCTAssertEqual(response.demonstrations?.first?.steps.count, 1)
        await state.prepareToQuit()

        let (alone, _, other) = try await respond(status: "message", rejected: .only)
        defer { other.remove() }
        XCTAssertEqual(alone.messages.last?.phase, "response")
        XCTAssertNil(alone.messages.last?.demonstrations, "A response whose only demonstration was rejected carries none.")
        XCTAssertFalse(alone.messages.contains { $0.demonstrations != nil })
        await alone.prepareToQuit()
    }

    @MainActor
    func testAnUnsupportedResponseSavesNoDemonstration() async throws {
        let (state, _, fixture) = try await respond(status: "unsupported")
        defer { fixture.remove() }
        XCTAssertEqual(state.messages.last?.role, "assistant")
        XCTAssertNil(state.messages.last?.demonstrations)
        await state.prepareToQuit()
    }

    /// A lad_demonstrate call LAD rejects, after the turn stages a good one
    /// or as its only demonstration.
    enum Rejected: String { case none, afterStaging, only }

    /// Runs one agent turn that stages a demonstration on the design it
    /// answers about, or on a rebuilt candidate it delivers.
    @MainActor
    private func respond(status: String, rejected: Rejected = .none, several: Bool = false) async throws
        -> (AppState, UUID, DemonstrationToolFixture) {
        let fixture = try DemonstrationToolFixture()
        let configuration: [String: Any] = ["status": status, "script": fixture.model.script, "rejected": rejected.rawValue,
                                            "several": several]
        let encoded = try JSONSerialization.data(withJSONObject: configuration).base64EncodedString()
        let codex = try FakeCodex(body: """
        python3 - <<'PY'
        import base64, fcntl, json, pathlib, time, uuid
        config=json.loads(base64.b64decode('\(encoded)'))
        control=pathlib.Path('.lad-tools')
        def attempt(name, arguments):
            identity=str(uuid.uuid4())
            pending=control/'requests'/f'{identity}.tmp'
            pending.write_text(json.dumps({'id':identity,'name':name,'arguments':arguments}))
            waiting=open(pending); fcntl.flock(waiting,fcntl.LOCK_EX)
            pending.replace(pending.with_suffix('.json'))
            response=control/'responses'/f'{identity}.json'
            deadline=time.monotonic()+60
            while not response.exists() and time.monotonic()<deadline: time.sleep(0.01)
            return json.loads(response.read_text())
        def call(name, arguments):
            value=attempt(name, arguments)
            assert not value.get('isError'), value
            return json.loads(value['content'][0]['text'])
        artifact='current'
        if config['status']=='ready':
            pathlib.Path('candidate.py').write_text(config['script'])
            artifact=call('lad_build',{'programPath':'candidate.py'})['artifactID']
        if config['rejected']!='only':
            call('lad_demonstrate',{'artifactID':artifact,'title':'The lid','steps':[{'highlight':[{'label':'Lid','parts':['lid']}],'caption':'The lid.'}]})
        if config['several']:
            call('lad_demonstrate',{'artifactID':artifact,'id':'base','title':'The base','steps':[{'highlight':[{'parts':['base']}]}]})
        if config['rejected']!='none':
            value=attempt('lad_demonstrate',{'artifactID':artifact,'title':'Out of reach','steps':[{'highlight':[{'parts':['lid']}]},{'jointPositions':{'slide':9}}]})
            assert value.get('isError') and 'steps[1]' in value['content'][0]['text'], value
        model=None
        if config['status']=='ready':
            model={'artifactID':artifact,'title':'Slider','summary':'Unchanged slider.','reorganizePartIDs':[]}
        pathlib.Path('model.json').write_text(json.dumps({'status':config['status'],'message':'Shown.','model':model}))
        PY
        """)
        let preferences = TestPreferences(codex: codex.executable.path)
        defer {
            codex.remove()
        }
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: fixture.directory.appendingPathComponent("autosaves")),
                             thumbnailRenderer: { _, _ in throw CancellationError() }, defaults: preferences.defaults)
        state.newProject()
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: fixture.parts),
                                       parts: fixture.parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        state.prompt = "Show me the lid."
        state.submit()
        let deadline = ContinuousClock.now + .seconds(60)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(state.isWorking)
        if state.isWorking { state.cancel() }
        XCTAssertNil(state.error)
        return (state, revision.id, fixture)
    }
}

/// Draws contact sheets as LAD does, and holds the one with a given caption
/// until told to go on, or for 5 seconds on the main thread, which could not tell it.
private final class SheetRecorder: @unchecked Sendable {
    struct Sheet {
        var frames: [(png: Data, label: String)]
        var width: Int, height: Int
        var onMainThread: Bool
    }
    private let lock = NSLock(), released = DispatchSemaphore(value: 0)
    private let held: String?
    private var sheets = [Sheet](), holding = false

    init(holding caption: String? = nil) { held = caption }

    var all: [Sheet] { lock.withLock { sheets } }
    var isHolding: Bool { lock.withLock { holding } }
    func release() { released.signal() }

    func compose(_ frames: [(png: Data, label: String)], _ width: Int, _ height: Int) throws -> Data {
        let onMainThread = Thread.isMainThread
        lock.withLock { sheets.append(Sheet(frames: frames, width: width, height: height, onMainThread: onMainThread)) }
        if let held, frames.contains(where: { $0.label.hasSuffix(held) }) {
            lock.withLock { holding = true }
            _ = released.wait(timeout: .now() + (onMainThread ? 5 : 60))
        }
        return try CADAgentContactSheet.compose(frames, tileWidth: width, tileHeight: height)
    }
}

/// Two boxes on a slider joint, with part metadata and a face of the lid.
@MainActor
struct DemonstrationToolFixture {
    let directory: URL
    let model = ModelSpec(title: "Slider", summary: "A lid sliding on a base.", units: "mm",
                          script: "result = cq.Workplane().box(4, 4, 2)")
    let parts: [PartNode]
    let lidFace = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 0)
    /// Facing corners of the two boxes, 2 mm apart, without joints.
    let corners = [CADFeatureID(kind: .vertex, solidIndex: 0, localIndex: 0), CADFeatureID(kind: .vertex, solidIndex: 1, localIndex: 0)]
    let preview: PreviewMesh

    /// Without joints, the boxes have one corner vertex each instead. A
    /// coupled fixture adds an arm on the lid whose Swing joint follows Travel
    /// through a cam: 0 up to Travel 0, rising to 10 at Travel 2 and back to
    /// 0 at Travel 5, beyond Swing's limit of 5 between Travel 1 and 3.5.
    /// `boxes` adds a folder of boxes, with IDs of 600 characters, to have that many.
    /// `origin` places the design away from the world's, and `travel` its lid along the slider.
    init(jointed: Bool = true, coupled: Bool = false, boxes: Int? = nil, at origin: [Double] = [0, 0, 0], travel: Double = 0) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-demonstration-tool-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let native = directory.appendingPathComponent("model.brep")
        try Data("DBRep_DrawableShape\n".utf8).write(to: native)
        func box(_ x: Double) -> [[Double]] {
            [[x-2,-2,-1],[x,-2,-1],[x,2,-1],[x-2,2,-1],[x-2,-2,1],[x,-2,1],[x,2,1],[x-2,2,1]].map(placed)
        }
        func placed(_ point: [Double]) -> [Double] { zip(point, origin).map { $0 + $1 } }
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        let solids = boxes ?? (coupled ? 3 : 2)
        var nodes = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
        if coupled { nodes.append(PartNode(id: "arm", name: "Arm", solidIndices: [2])) }
        if boxes != nil {
            nodes.append(PartNode(id: "boxes", name: "Boxes", solidIndices: [], children: (nodes.count..<solids).map {
                PartNode(id: "\($0)-".padding(toLength: 600, withPad: "box", startingAt: 0), name: "Box \($0)", solidIndices: [$0])
            }))
        }
        parts = nodes
        var mesh = PreviewMesh(vertices: (0..<solids).flatMap { box(-1 + 4 * Double($0)) },
            triangles: (0..<solids).flatMap { solid in faces.map { $0.map { $0 + 8 * solid } } },
            edges: [], bounds: placed([-3, -2, -1]) + placed([-1 + 4 * Double(solids - 1), 2, 1]), volume: 32 * Double(solids), area: 56 * Double(solids),
            solids: solids, faces: 6 * solids, buildSeconds: 0, threads: 1, stepPath: directory.appendingPathComponent("model.step").path,
            triangleSolids: (0..<solids).flatMap { Array(repeating: $0, count: 12) }, parts: nodes,
            brepPath: native.path)
        // One face stands for each box's whole surface.
        mesh.topology = CADTopology(vertices: [], edges: [],
            faces: (0..<solids).map { solid in
                CADFace(id: CADFeatureID(kind: .face, solidIndex: solid, localIndex: 0), type: "PLANE", area: 8,
                        center: placed([-2 + 4 * Double(solid), 0, 1]), normal: [0, 0, 1])
            },
            parts: (0..<solids).map { solid in
                let x = -1 + 4 * Double(solid)
                return CADPart(solidIndex: solid, area: 56, volume: 32, bounds: placed([x - 2, -2, -1]) + placed([x, 2, 1]),
                               centroid: placed([x - 1, 0, 0]))
            })
        mesh.triangleFaces = (0..<solids).flatMap { Array(repeating: $0, count: 12) }
        guard jointed else {
            mesh.topology?.vertices = [CADVertex(id: corners[0], position: placed([-1, -2, 1])),
                                       CADVertex(id: corners[1], position: placed([1, -2, 1]))]
            preview = mesh
            return
        }
        var motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "a", part: "base", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0]),
            .init(id: "b", part: "lid", origin: [0, 0, 0], xAxis: [0, 1, 0], zAxis: [1, 0, 0])], joints: [
                .init(id: "slide", name: "Travel", type: .slider, parent: "a", child: "b", position: travel, limits: [-5, 5])])
        if coupled {
            motion.connectors += [.init(id: "c", part: "lid", origin: [0, 0, 0], xAxis: [1, 0, 0], zAxis: [0, 0, 1]),
                                  .init(id: "d", part: "arm", origin: [0, 0, 0], xAxis: [1, 0, 0], zAxis: [0, 0, 1])]
            motion.joints.append(.init(id: "swing", name: "Swing", type: .slider, parent: "c", child: "d", limits: [0, 5]))
            motion.couplings = [.table(id: "cam", driver: "slide", follower: "swing", samples: [[-5, 0], [0, 0], [2, 10], [5, 0]])]
        }
        mesh.assemblyMotion = motion
        mesh.assemblyPose = try motion.solve(parts: parts)
        preview = mesh
    }

    func tools() throws -> CADAgentTools {
        try CADAgentTools(directory: directory, python: "/missing/python", threads: 1, current: model,
                          currentPreview: preview, engine: EngineService(), partLayout: PartLayout(nodes: parts))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
