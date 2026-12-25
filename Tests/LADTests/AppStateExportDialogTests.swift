import AppKit
import XCTest
@testable import LAD

/// LAD goes on working while an export's dialog is open. The file holds the
/// design the user chose to export, or the user is told that there is none.
@MainActor
final class AppStateExportDialogTests: XCTestCase {
    private static let changed = "“Chosen” was not exported because the design changed in the meantime. Export it again to save the design as it is now."
    private static let working = "“Chosen” was not exported because LAD started working on the design. Export it again when the work is done."
    private let face = CADFeatureID(kind: .face, solidIndex: 1, localIndex: 5)

    func testADesignChangedWhileTheDialogIsOpenIsNotExported() throws {
        let fixture = try Fixture(self)
        for (kind, export) in exports {
            let changes: [(String, Bool, (AppState) throws -> Void)] = [
                ("another version", true, { try fixture.commit(BoxPreview.make([[0, 0, 0, 9, 9, 9]], path: "/tmp/newer"), to: $0) }),
                // Exports have every part where the program builds it.
                ("another pose", false, { state in
                    state.setJointPosition("hinge", to: 30)
                    Self.runDialog { state.assemblyPose?.positions["hinge"] == 30 && !state.isSolvingAssembly }
                }),
                // A drawing of a face has neither colors nor part names.
                ("a color from an agent", kind != "face", { try fixture.commit(nil, to: $0) }),
                ("a part's name", kind != "face", { $0.renamePartNode("lid", to: "Cover") }),
                ("a message", false, { $0.messages.append(ChatMessage(role: "user", content: "Asked elsewhere")) }),
                ("a hidden part", false, { $0.togglePartVisibility([0]) }),
            ]
            for (name, refuses, change) in changes {
                let state = try fixture.state(), context = "\(kind), \(name)"
                var answered = 0
                state.runExportPanel = { _ in
                    answered += 1
                    do { try change(state) } catch { XCTFail("\(context): \(error)") }
                    return fixture.target
                }
                export(state)
                XCTAssertEqual(answered, 1, context)
                XCTAssertEqual(state.error, refuses ? Self.changed : nil, context)
                XCTAssertEqual(state.isWorking, !refuses, context)
                state.cancel()
                guard refuses else { continue }

                // Chosen again, the design is exported as it is now.
                state.runExportPanel = { _ in fixture.target }
                if kind == "selected parts" { state.selectParts([0]) }
                guard kind != "face" || state.canExportFaceDXF(face) else { continue }
                export(state)
                XCTAssertTrue(state.isWorking, context)
                XCTAssertNil(state.error, context)
                state.cancel()
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
    }

    func testARequestThatBeganWhileTheDialogWasOpenGoesOn() throws {
        let codex = try FakeCodex(responseJSON: #"{"kind":"answer","message":"Done."}"#, delay: 60)
        defer { codex.remove() }
        let fixture = try Fixture(self, codex: codex)
        for (kind, export) in exports {
            let state = try fixture.state()
            state.runExportPanel = { _ in
                state.prompt = "Make it taller"
                state.submit()
                return fixture.target
            }
            export(state)
            XCTAssertTrue(state.hasRequestInProgress, kind)
            XCTAssertEqual(state.activity, "Designing…", kind)
            XCTAssertEqual(state.error, Self.working, kind)
            state.cancel()
        }
    }

    func testACanceledDialogAndAClosedDesignGetNoMessage() throws {
        let fixture = try Fixture(self)
        for (kind, export) in exports {
            var state = try fixture.state()
            state.runExportPanel = { _ in
                do { try fixture.commit(BoxPreview.make([[0, 0, 0, 9, 9, 9]], path: "/tmp/newer"), to: state) } catch { XCTFail("\(kind): \(error)") }
                return nil
            }
            export(state)
            XCTAssertNil(state.error, kind)
            XCTAssertFalse(state.isWorking, kind)

            state = try fixture.state()
            state.runExportPanel = { _ in state.newProject(); return fixture.target }
            export(state)
            XCTAssertNil(state.error, kind)
            XCTAssertFalse(state.isWorking, kind)
        }
    }

    func testEveryDialogSuggestsTheNameInTheHeader() throws {
        let fixture = try Fixture(self), state = try fixture.state(), e = { String(repeating: "é", count: $0) }
        for (header, design, export) in [
            ("Bracket 2.5mm", "Bracket 2.5mm", "Bracket 2.5mm"), ("2.5", "2.5", "2.5"), ("Bracket (2)", "Bracket (2)", "Bracket (2)"),
            // Finder shows the colon as a slash.
            ("3:4\" pipe & cap", "3 4\" pipe & cap", "3 4\" pipe & cap"), ("Bracket.step", "Bracket.step", "Bracket"), ("Case.lad", "Case", "Case"),
            (".5 mm shim", "0.5 mm shim", "0.5 mm shim"), ("!!!", "!!!", "!!!"), ("Geha\u{308}use", "Gehäuse", "Gehäuse"), ("👩‍🔧 jig", "👩‍🔧 jig", "👩‍🔧 jig"),
            (e(110), e(110), e(110)),
        ] {
            state.projectURL = fixture.target.deletingLastPathComponent().appendingPathComponent("\(header).lad")
            XCTAssertNotEqual(state.title, state.projectDisplayName)
            func check(_ panel: NSSavePanel?, _ expected: String, line: UInt = #line) {
                XCTAssertEqual(panel.map { Array($0.nameFieldStringValue.utf8) }, Array(expected.utf8), "\(panel?.nameFieldStringValue ?? "No panel") for \(expected)", line: line)
            }
            var panel: NSSavePanel?
            state.runExportPanel = { panel = $0; return nil }
            state.runSaveNewPanel = { panel = $0; return nil }
            state.runSaveAsPanel = { panel = $0; return nil }
            let isLong = header == e(110)
            state.saveNewProject()
            check(panel, isLong ? "\(e(107)) copy.lad" : "\(design) copy.lad")
            state.saveProject(as: true)
            check(panel, "\(design).lad")
            XCTAssertEqual(state.suggestedFilename(), design, "Suggested when LAD quits and can't save.")
            state.selectParts([0, 1])
            state.exportSelectedPartsSTEP()
            check(panel, isLong ? "\(e(102)) selected parts.step" : "\(export) selected parts.step")
            state.exportFaceDXF(face)
            check(panel, isLong ? "\(e(107)) - Lid.dxf" : "\(export) - Lid.dxf")
            state.exportSTEP()
            check(panel, "\(export).step")
            let box = try XCTUnwrap(panel?.accessoryView?.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "Export individual parts" })
            box.performClick(nil)
            check(panel, export)
            box.performClick(nil)
            check(panel, "\(export).step")
        }
    }

    func testAPartsDialogSuggestsThePartsName() throws {
        let fixture = try Fixture(self), state = try fixture.state()
        for (name, expected) in [("Lid 2.5mm (left)", "Lid 2.5mm (left).step"), ("Lid.step", "Lid.step"), ("1/2 rail", "1 2 rail.step"), ("...", "Part.step")] {
            let lid = PartNode(id: "lid", name: name, solidIndices: [1])
            for node in [lid, PartNode(id: "folder", name: name, solidIndices: [], children: [PartNode(id: "base", name: "Base", solidIndices: [0]), lid])] {
                state.revisions[0].partLayout = PartLayout(nodes: [node])
                var suggested: String?
                state.runExportPanel = { suggested = $0.nameFieldStringValue; return nil }
                state.exportPartsSTEP(in: node)
                XCTAssertEqual(suggested, expected)
            }
        }
    }

    /// Runs the main loop as an open dialog does.
    private static func runDialog(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 15)
        while !condition(), Date() < deadline { RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.02)) }
        XCTAssertTrue(condition(), "LAD goes on while a dialog is open.")
    }

    private var exports: [(String, (AppState) -> Void)] {
        [("design", { $0.exportSTEP() }), ("selected parts", { $0.exportSelectedPartsSTEP() }),
         ("part", { state in
             guard let lid = state.partTree.flatMap(\.flattened).first(where: { !$0.solidIndices.isEmpty }) else { return XCTFail("No part") }
             state.exportPartsSTEP(in: lid)
         }),
         ("face", { [face] in $0.exportFaceDXF(face) })]
    }

    @MainActor
    private final class Fixture {
        let target: URL
        private let root: URL
        private let preferences: TestPreferences
        private var states: [AppState] = []
        private var paths = 0

        init(_ test: XCTestCase, codex: FakeCodex? = nil) throws {
            // macOS makes no save panel at times, such as while the display sleeps.
            guard NSSavePanel.perform(NSSelectorFromString("savePanel"))?.takeUnretainedValue() is NSSavePanel else {
                throw XCTSkip("macOS made no save panel.")
            }
            root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-export-dialog-\(UUID())", isDirectory: true)
            target = root.appendingPathComponent("Chosen")
            preferences = TestPreferences(codex: codex?.executable.path ?? "/nonexistent/codex")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            test.addTeardownBlock { @MainActor [self] in
                for state in states { state.cancel(); state.newProject() }
                try? FileManager.default.removeItem(at: root)
                ProjectPackage.clearSessionCache()
            }
        }

        /// A design of two parts, one selected, shown without an engine.
        func state() throws -> AppState {
            let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("\(states.count)")),
                                 python: "/nonexistent/python", thumbnailRenderer: { _, _ in throw CancellationError() },
                                 geometryCache: nil, defaults: preferences.defaults)
            states.append(state)
            state.newProjectWithSubmittedRequest()
            var preview = BoxPreview.make([[0, 0, 0, 2, 3, 4], [20, 7, 9, 25, 9, 12]], path: "/tmp/shown")
            let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "lid", name: "Lid", solidIndices: [1])]
            let motion = AssemblyMotion(grounded: ["base"], connectors: [
                AssemblyConnector(id: "a", part: "base", origin: [0, 0, 0]), AssemblyConnector(id: "b", part: "lid", origin: [0, 0, 0])
            ], joints: [AssemblyJoint(id: "hinge", name: "Lid angle", type: .revolute, parent: "a", child: "b", limits: [-120, 120])])
            preview.parts = parts
            preview.assemblyMotion = motion
            preview.assemblyPose = try motion.solve(parts: parts)
            let revision = ProjectRevision(model: .bracket, preview: preview, partLayout: PartLayout(nodes: parts), parts: parts)
            state.revisions = [revision]
            state.selectedRevisionID = revision.id
            XCTAssertTrue(state.loadStoredRevision())
            state.selectParts([1])
            return state
        }

        /// An external agent commits another version, or only a color.
        func commit(_ preview: PreviewMesh?, to state: AppState) throws {
            let id = UUID()
            try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: "agent", name: "Agent"), request: "Change it")
            let snapshot = state.agentSnapshot()
            var model = ModelSpec.bracket
            if preview != nil { model.title = "Changed" }
            let changes = preview == nil ? [CADPartColorChange(partID: "lid", color: PartColor(red: 0.8, green: 0.1, blue: 0.1))] : []
            _ = try state.commitExternalAgent(ProjectAgentCandidate(model: model, preview: preview ?? XCTUnwrap(state.mesh), colorChanges: changes),
                                              taskID: id, artifactID: preview == nil ? "current" : "candidate",
                                              expectedStateToken: snapshot.stateToken, key: UUID().uuidString, snapshot: snapshot)
        }
    }
}
