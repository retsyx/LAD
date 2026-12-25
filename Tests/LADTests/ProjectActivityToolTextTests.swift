import AppKit
import XCTest
@testable import LAD

@MainActor
final class ProjectActivityToolTextTests: XCTestCase {
    private static let measured = """
    {
      "bounds": [-40, -25.5, 0],
      "faces": [
        {
          "area": 251.99999999999997,
          "id": {"index": 0, "kind": "face"},
          "type": "PLANE"
        }
      ],
      "path": "/work/a.step"
    }
    """

    private static func measurement() throws -> ProjectActivityEvent {
        let result = try CADAgentToolResult(metadata: ["bounds": [-40, -25.5, 0], "path": "/work/a.step", "faces": [
            ["area": 251.99999999999997, "id": ["kind": "face", "index": 0], "type": "PLANE"]]])
        return event("lad_measure", output: CADAgentBridge.json(result.envelope))
    }

    private static func event(_ title: String, category: String = "tool", status: String = "completed", output: String) -> ProjectActivityEvent {
        ProjectActivityEvent(id: "task:1", category: category, title: title, status: status, output: output)
    }

    private func readable(_ output: String, title: String = "lad_inspect", category: String = "tool") -> String {
        Self.event(title, category: category, output: output).readable(output)
    }

    func testAResultOfLADsToolsIsLaidOutOverLines() throws {
        let event = try Self.measurement(), output = try XCTUnwrap(event.output)
        XCTAssertEqual(event.readable(output), Self.measured)
        XCTAssertEqual(event.readable(Self.measured), Self.measured)
        XCTAssertEqual(readable("{}"), "{}")
        XCTAssertEqual(readable("[ ]"), "[]")
    }

    func testNumbersAndTheOrderOfKeysStay() {
        XCTAssertEqual(readable(#"{"b":1.50,"a":-0.0,"c":[6.123233995736766e-17,1E+3],"d":null,"é":"\u00e9\"\\"}"#), #"""
        {
          "b": 1.50,
          "a": -0.0,
          "c": [6.123233995736766e-17, 1E+3],
          "d": null,
          "é": "\u00e9\"\\"
        }
        """#)
        let numbers = (0..<40).map(String.init).joined(separator: ",")
        let laidOut = readable("[" + numbers + "]")
        XCTAssertEqual(laidOut.filter { !$0.isWhitespace }, "[" + numbers + "]")
        XCTAssertTrue(laidOut.split(separator: "\n").allSatisfy { $0.count <= 72 })
        XCTAssertEqual(laidOut.split(separator: "\n").count, 5)
    }

    func testATextInAResultHasItsOwnLines() {
        XCTAssertEqual(readable(#"{"log":"Line 1\n  Line \"2\"\r\n","ok":true}"#), """
        {
          "log": "Line 1
              Line "2"
            ",
          "ok": true
        }
        """)
    }

    func testOtherTextStaysExactlyAsItIs() {
        for text in ["The CAD engine could not build this design.\n\nLine 3: {\"a\":1}", "", "{kind, solidIndex}", #"{"a":1"#, #"{"a":1}}"#,
                     #"{"a":tru}"#, #"{"a":"b}"#, "[1,]", "{\"a\":1} and more", String(repeating: "[", count: 5_000), "12", "\"text\""] {
            XCTAssertEqual(readable(text), text)
        }
        let json = #"{"content":[{"type":"text","text":"{}"}]}"#
        XCTAssertEqual(readable(json, title: "cat result.json", category: "command"), json)
        XCTAssertEqual(readable(json, title: "Edit · result.json", category: "file_change"), json)
        // A text view cannot show so many lines.
        let long = "[" + String(repeating: "[1],", count: ProjectActivityToolText.maximumLength / 4) + "[1]]"
        XCTAssertTrue(readable(long) == long)
    }

    func testANoteBelowAResultStays() throws {
        let event = try Self.measurement(), note = "\n\nThe design is full, so LAD did not keep this step’s image or files."
        XCTAssertEqual(event.readable(try XCTUnwrap(event.output) + note), Self.measured + note)
    }

    func testAnImagesPathIsShownOnce() throws {
        let image = #",{"type":"image_path","path":"/work/view.png","mimeType":"image/png"}]}"#
        XCTAssertEqual(readable(#"{"content":[{"type":"text","text":"{\"imagePath\":\"/work/view.png\"}"}"# + image), """
        {
          "imagePath": "/work/view.png"
        }
        """)
        XCTAssertEqual(readable(#"{"content":[{"type":"text","text":"Top view"}"# + image), "Top view\n\n/work/view.png")
    }

    func testResultsOfOtherServersAreLaidOutForBothAgents() throws {
        let text = #"{"hits":[{"title":"M4 screw","sizes":[4,8]}],"took":12}"#
        let expected = """
        {
          "hits": [
            {
              "title": "M4 screw",
              "sizes": [4, 8]
            }
          ],
          "took": 12
        }
        """
        // Claude Code reports the texts of a result, and Codex the whole result.
        XCTAssertEqual(readable(text, title: "parts · search"), expected)
        var starts: [String: Date] = [:]
        func codex(_ result: [String: Any]) throws -> String {
            let event = try XCTUnwrap(CodexActivity.event(item: ["type": "mcpToolCall", "id": "1", "server": "parts", "tool": "search",
                "status": "completed", "arguments": [:], "result": result], id: "1", completed: true, starts: &starts))
            return event.readable(try XCTUnwrap(event.output))
        }
        let block = ["type": "text", "text": text], structured = try JSONSerialization.jsonObject(with: Data(text.utf8))
        XCTAssertEqual(try codex(["content": [block], "structuredContent": structured, "_meta": NSNull()]), expected)
        XCTAssertEqual(try codex(["content": [["type": "text", "text": "One hit\nfound"], block], "structuredContent": ["total": 1]]),
                       "One hit\nfound\n\n" + expected + "\n\n{\n  \"structuredContent\": {\"total\": 1}\n}")
    }

    func testCopyingGivesTheShownTextAndTheRecordStays() throws {
        let event = try Self.measurement(), recorded = event.output
        XCTAssertTrue(ProjectActivityTranscript.text(for: event).hasSuffix("Output:\n" + Self.measured))
        XCTAssertEqual(event.output, recorded)
        XCTAssertEqual(recorded, CADAgentBridge.json(["content": [["type": "text", "text":
            #"{"bounds":[-40,-25.5,0],"faces":[{"area":251.99999999999997,"id":{"index":0,"kind":"face"},"type":"PLANE"}],"path":"/work/a.step"}"#]]]))
    }

    /// Each line of a result is drawn at its own height and indentation, within
    /// the narrowest pane.
    func testAResultIsDrawnOverLines() async throws {
        TestScreen.hold()
        let pane = try ActivityPane(Self.measurement(), width: 480)
        defer { pane.close() }
        let view = try await pane.text()
        let lines = Self.measured.split(separator: "\n")
        try await pane.wait(for: lines.map { line in
            let indentation = line.prefix { $0 == " " }.count
            return indentation..<line.count
        }, in: view)
        XCTAssertEqual(view.string, Self.measured)
        XCTAssertFalse(try XCTUnwrap(view.enclosingScrollView).hasHorizontalScroller)
    }

    /// A long line continues below its beginning, and takes a wider pane's width.
    func testALongLineOfAToolIsDrawnWithinThePane() async throws {
        TestScreen.hold()
        let text = "{\"note\":\"" + Array(repeating: "wwwwwwwww", count: 10).joined(separator: " ") + "\"}"
        let pane = try ActivityPane(Self.event("lad_validate", output: text), width: 480)
        defer { pane.close() }
        let view = try await pane.text()
        // Between 55 and 58 columns, by the kind of scroll bar.
        try await pane.wait(for: [0..<1, 2..<50, 4..<53, 4..<14, 0..<1], in: view)
        pane.resize(to: 900)
        try await pane.wait(for: [0..<1, 2..<111, 0..<1], in: view)
        pane.resize(to: 480)
        try await pane.wait(for: [0..<1, 2..<50, 4..<53, 4..<14, 0..<1], in: view)
    }

    /// A command's output keeps its lines, however long they are.
    func testACommandsOutputIsNotWrapped() async throws {
        TestScreen.hold()
        let output = "name  width\n" + String(repeating: "w ", count: 100) + "\nend"
        let pane = try ActivityPane(Self.event("make", category: "command", output: output), width: 480)
        defer { pane.close() }
        let view = try await pane.text()
        XCTAssertEqual(view.string, output)
        XCTAssertGreaterThan(view.frame.width, 200 * ActivityPane.column)
        XCTAssertTrue(try XCTUnwrap(view.enclosingScrollView).hasHorizontalScroller)
    }

    func testALongResultIsLaidOutToo() async throws {
        TestScreen.hold()
        let result = try CADAgentToolResult(metadata: ["items": (0..<4_000).map { ["area": Double($0) / 7, "index": $0] as [String: Any] }])
        let event = Self.event("lad_inspect", output: CADAgentBridge.json(result.envelope)), output = try XCTUnwrap(event.output)
        XCTAssertGreaterThan(output.utf8.count, 100_000)
        let pane = try ActivityPane(event, width: 480)
        defer { pane.close() }
        let view = try await pane.text(), expected = event.readable(output)
        let deadline = ContinuousClock.now + .seconds(20)
        while view.string != expected, .now < deadline { try await pane.settle() }
        XCTAssertTrue(view.string == expected)
        XCTAssertLessThanOrEqual(view.frame.width, 480)
    }
}

/// Tool Activity in its own window, with one event open.
@MainActor
private final class ActivityPane {
    static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let column = font.maximumAdvancement.width
    private let controller = ProjectActivityPanelController(), panel: NSPanel, folder: URL

    init(_ event: ProjectActivityEvent, width: Double) throws {
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to draw Tool Activity.") }
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-activity-text-\(UUID())", isDirectory: true)
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: folder), defaults: TestPreferences(codex: "/missing/codex").defaults)
        state.projectActivity.restore([ProjectTaskAudit(model: "test-model", reasoningEffort: "high", status: "completed", events: [event])])
        controller.show(state: state, owner: nil)
        panel = try XCTUnwrap(controller.panel)
        resize(to: width)
    }

    func resize(to width: Double) { panel.setContentSize(NSSize(width: width, height: 480)) }

    func close() {
        controller.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func settle() async throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
    }

    /// Opens the event with its triangle and returns its output's view.
    func text() async throws -> NSTextView {
        func views(in view: NSView) -> [NSTextView] { (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(views) }
        let content = try XCTUnwrap(panel.contentView), deadline = ContinuousClock.now + .seconds(20)
        try await settle()
        while .now < deadline {
            for y in stride(from: 141.0, through: 165, by: 6) {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 36, y: content.bounds.height - y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                }
                for _ in 0..<4 { try await settle() }
                if let view = views(in: content).last { return view }
            }
        }
        throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "Tool Activity does not open its event."])
    }

    /// Waits until the view shows ink in just these columns of its lines, and
    /// none below them.
    func wait(for expected: [Range<Int>], in view: NSTextView, file: StaticString = #filePath, line: UInt = #line) async throws {
        var drawn: [Range<Int>?] = []
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            try await settle()
            drawn = try ink(in: view, lines: expected.count + 1)
            if drawn == expected + [nil] { return }
        } while .now < deadline
        XCTFail("Drawn columns: \(drawn.map { $0.map { "\($0)" } ?? "none" })", file: file, line: line)
    }

    private func ink(in view: NSTextView, lines: Int) throws -> [Range<Int>?] {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.visibleRect))
        view.cacheDisplay(in: view.visibleRect, to: bitmap)
        let scale = Double(bitmap.pixelsWide) / view.visibleRect.width
        let height = NSLayoutManager().defaultLineHeight(for: Self.font), left = view.textContainerOrigin.x + (view.textContainer?.lineFragmentPadding ?? 0)
        let columns = Int((view.visibleRect.width - left) / Self.column)
        return (0..<lines).map { line in
            let top = view.textContainerOrigin.y + Double(line) * height
            let rows = Int(top * scale) + 1..<Int((top + height) * scale) - 1
            let inked = (0..<columns).filter { column in
                // Away from the edges, which the neighbors' curves can touch.
                let x = left + (Double(column) + 0.15) * Self.column
                return (Int(x * scale)...Int((x + 0.7 * Self.column) * scale)).contains { pixel in
                    rows.contains { row in
                        (bitmap.colorAt(x: pixel, y: row)?.usingColorSpace(.deviceGray)?.whiteComponent ?? 0) > 0.45
                    }
                }
            }
            return inked.first.map { $0..<(inked.last ?? $0) + 1 }
        }
    }
}
