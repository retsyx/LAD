import AppKit
import Foundation
import XCTest
@testable import LAD

final class AppStateSTEPColorExportTests: XCTestCase {
    private let red = PartColor(red: 0.85, green: 0.12, blue: 0.08)
    private let blue = PartColor(red: 0.08, green: 0.2, blue: 0.85)
    private let green = PartColor(red: 0.12, green: 0.75, blue: 0.25)

    @MainActor
    func testApprovedIndividualExportReplacesTheCompleteExistingFolder() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let parts = try XCTUnwrap(fixture.preview.parts)
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview,
            partLayout: PartLayout(nodes: parts), parts: parts, partColors: ["first": red, "second": blue])
        fixture.state.revisions = [revision]
        fixture.state.selectedRevisionID = revision.id
        XCTAssertTrue(fixture.state.loadStoredRevision())
        let folder = fixture.directory.appendingPathComponent("Existing individual export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("previous STEP".utf8).write(to: folder.appendingPathComponent("First.step"))
        try Data("obsolete part".utf8).write(to: folder.appendingPathComponent("Obsolete.step"))
        fixture.state.exportSTEP(to: folder, for3DPrinting: true,
                                 exportIndividualParts: true, replaceExisting: true)
        try await finish(fixture.state, expecting: folder)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["First.step", "Second.step"])
        let first = try await readParts(folder.appendingPathComponent("First.step"))
        let second = try await readParts(folder.appendingPathComponent("Second.step"))
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(try XCTUnwrap(first.first).volume, 24, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(second.first).volume, 30, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(first.first).bounds[2], 0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(second.first).bounds[2], 0, accuracy: 1e-6)
        XCTAssertEqual(fixture.state.revisions.map(\.id), [revision.id])
    }

    @MainActor
    func testIndividualPartsUseCurrentNamesColorsAndPrintingPlacement() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let parts = try XCTUnwrap(fixture.preview.parts)
        var layout = PartLayout(nodes: parts)
        try layout.rename("first", to: "Base")
        try layout.rename("second", to: "Lid")
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview,
            partLayout: layout, parts: parts, partColors: ["first": red, "second": blue])
        fixture.state.revisions = [revision]
        fixture.state.selectedRevisionID = revision.id
        XCTAssertTrue(fixture.state.loadStoredRevision())
        let native = URL(fileURLWithPath: try XCTUnwrap(fixture.preview.brepPath))
        let nativeBefore = try Data(contentsOf: native)
        let folder = fixture.directory.appendingPathComponent("Individual parts", isDirectory: true)
        fixture.state.exportSTEP(to: folder, for3DPrinting: true, exportIndividualParts: true)
        try await finish(fixture.state, expecting: folder)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["Base.step", "Lid.step"])
        let base = try await readParts(folder.appendingPathComponent("Base.step"))
        let lid = try await readParts(folder.appendingPathComponent("Lid.step"))
        XCTAssertEqual(base.count, 1)
        XCTAssertEqual(lid.count, 1)
        let a = try XCTUnwrap(base.first), b = try XCTUnwrap(lid.first)
        XCTAssertEqual(a.volume, 24, accuracy: 1e-6)
        XCTAssertEqual(b.volume, 30, accuracy: 1e-6)
        XCTAssertEqual(a.bounds[2], 0, accuracy: 1e-6)
        XCTAssertEqual(b.bounds[2], 0, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(max(b.bounds[0] - a.bounds[3], a.bounds[0] - b.bounds[3],
                                       b.bounds[1] - a.bounds[4], a.bounds[1] - b.bounds[4]), 50 - 1e-6)
        for (part, color) in [(a, red), (b, blue)] {
            let actual = try XCTUnwrap(part.color)
            for (value, expected) in zip(actual, [color.red, color.green, color.blue]) {
                XCTAssertEqual(value, expected, accuracy: 1e-5)
            }
        }
        XCTAssertEqual(try Data(contentsOf: native), nativeBefore)
        XCTAssertEqual(fixture.state.revisions.map(\.id), [revision.id])
    }

    @MainActor
    func testExportsHaveTheNamesAndFoldersThePartsListShows() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts)
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview,
                                       partLayout: PartLayout(nodes: parts), parts: parts)
        state.newProject()
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        try state.renameProject(to: "Größe 2")
        let name = state.projectDisplayName
        XCTAssertEqual(name, "Größe 2")
        func exported(_ file: String, solidIndices: Set<Int>? = nil, for3DPrinting: Bool = false,
                      during change: () -> Void = {}) async throws -> String {
            let url = fixture.directory.appendingPathComponent(file)
            state.exportSTEP(to: url, solidIndices: solidIndices, for3DPrinting: for3DPrinting)
            change()
            try await finish(state, expecting: url)
            return try await stepTree(Data(contentsOf: url))
        }
        let asBuilt = try await exported("as-built.step")
        XCTAssertEqual(asBuilt, "Größe 2{Parts{First, Second}}")

        state.createPartFolder(named: "Arm/1")
        let folder = try XCTUnwrap(state.partTree.flatMap(\.flattened).first { $0.name == "Arm/1" })
        state.movePartNodes(["first"], toParent: folder.id)
        state.renamePartNode("first", to: "Bob's \\lid")
        XCTAssertNil(state.error)
        let whole = try await exported("whole.step") { state.renamePartNode("second", to: "Later") }
        XCTAssertEqual(whole, "Größe 2{Parts{Second}, Arm/1{Bob's \\lid}}", "An export has the names of the moment it was chosen.")
        let renamed = try await exported("renamed.step", for3DPrinting: true)
        XCTAssertEqual(renamed, "Größe 2{Parts{Later}, Arm/1{Bob's \\lid}}")
        let first = try XCTUnwrap(state.partTree.flatMap(\.flattened).first { $0.id == "first" })
        let selected = try await exported("selected.step", solidIndices: Set(first.solidIndices))
        XCTAssertEqual(selected, "Größe 2{Arm/1{Bob's \\lid}}")

        let individual = fixture.directory.appendingPathComponent("Individual names", isDirectory: true)
        state.exportSTEP(to: individual, exportIndividualParts: true)
        try await finish(state, expecting: individual)
        let later = try await stepTree(Data(contentsOf: individual.appendingPathComponent("Later.step")))
        XCTAssertEqual(later, "Größe 2{Parts{Later}}")

        // The agents working on the design export it under the same names.
        XCTAssertEqual(state.agentSnapshot().versions.projectName, name)
    }

    @MainActor
    func testIndividualSubsetReplayRetainsRenamedPartAndCapturedColor() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let generated = try XCTUnwrap(fixture.preview.parts)
        func permuted(_ nodes: [PartNode]) -> [PartNode] {
            nodes.map { node in
                var value = node
                value.solidIndices = node.solidIndices.map { fixture.preview.solids - 1 - $0 }
                if let children = node.children { value.children = permuted(children) }
                return value
            }
        }
        let savedParts = permuted(generated)
        let oldSecond = try XCTUnwrap(savedParts.flatMap(\.flattened).first { $0.id == "second" })
        var layout = PartLayout(nodes: savedParts)
        try layout.rename("second", to: "Renamed lid")
        let cached = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: fixture.preview.bounds,
            volume: fixture.preview.volume, area: fixture.preview.area, solids: fixture.preview.solids,
            faces: fixture.preview.faces, buildSeconds: 0, threads: 2,
            stepPath: fixture.directory.appendingPathComponent("unregistered.step").path, parts: savedParts)
        let revision = ProjectRevision(model: fixture.model, preview: cached,
            partLayout: layout, parts: savedParts, partColors: ["first": red, "second": blue])
        fixture.state.revisions = [revision]
        fixture.state.selectedRevisionID = revision.id
        XCTAssertTrue(fixture.state.loadStoredRevision())
        let folder = fixture.directory.appendingPathComponent("Selected parts", isDirectory: true)
        fixture.state.exportSTEP(to: folder, solidIndices: Set(oldSecond.solidIndices), exportIndividualParts: true)
        fixture.state.setPartColor(green, for: "second")
        try await finish(fixture.state, expecting: folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Renamed lid.step"])
        let exported = try await readParts(folder.appendingPathComponent("Renamed lid.step"))
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: blue, in: exported)
        let tree = try await stepTree(Data(contentsOf: folder.appendingPathComponent("Renamed lid.step")))
        XCTAssertEqual(tree, "\(fixture.state.projectDisplayName){Parts{Renamed lid}}", "Names follow the parts of a rebuilt design.")
        XCTAssertEqual(fixture.state.revisions[0].partColors?["second"], green)
        XCTAssertEqual(fixture.state.revisions.map(\.id), [revision.id])
    }

    @MainActor
    func testExportingARowLeavesOutPartsWithSelectedFeatures() async throws {
        try requireRuntime()
        guard NSSavePanel.perform(NSSelectorFromString("savePanel")) != nil else { throw XCTSkip("Save panels are unavailable.") }
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts)
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview,
            partLayout: PartLayout(nodes: parts), parts: parts, partColors: ["first": red, "second": green])
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let first = try XCTUnwrap(parts.flatMap(\.flattened).first { $0.id == "first" })
        let second = try XCTUnwrap(parts.flatMap(\.flattened).first { $0.id == "second" })
        let vertex = CADFeatureID(kind: .vertex, solidIndex: first.solidIndices[0], localIndex: 0)
        state.selectFeatures([vertex])
        XCTAssertEqual(state.selectedPartSolids, Set(first.solidIndices))

        let row = fixture.directory.appendingPathComponent("row.step")
        state.runExportPanel = { _ in row }
        state.exportPartsSTEP(in: second)
        try await finish(state, expecting: row)
        var exported = try await readParts(row)
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)
        XCTAssertEqual(state.selectedFeatures, [vertex])

        let selection = fixture.directory.appendingPathComponent("selection.step")
        state.runExportPanel = { _ in selection }
        state.exportSelectedPartsSTEP()
        try await finish(state, expecting: selection)
        exported = try await readParts(selection)
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: red, in: exported)
    }

    /// Nothing is exported when an agent commits another version while the
    /// dialog is open. Exported again, the file holds that version.
    @MainActor
    func testEveryExportHoldsTheDesignShownWhenItWasChosen() async throws {
        try requireRuntime()
        guard NSSavePanel.perform(NSSelectorFromString("savePanel")) != nil else { throw XCTSkip("Save panels are unavailable.") }
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts)
        let changed = ModelSpec(title: "Changed fixture", summary: "Larger bodies.", units: "mm", script: """
        result=cq.Assembly(name='Parts', metadata={'lad_id':'parts'})
        result.add(cq.Solid.makeBox(3,3,4), name='First', metadata={'lad_id':'first'})
        result.add(cq.Solid.makeBox(5,2,4), name='Second', loc=cq.Location((20,7,9)), metadata={'lad_id':'second'})
        """)
        let newer = try await fixture.engine.buildPreview(changed, python: EngineService.defaultPython, threads: 2)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: newer.stepPath).deletingLastPathComponent()) }
        func commit() throws {
            let id = UUID()
            try state.beginExternalAgentAudit(id: id, client: ProjectExternalAgentIdentity(clientID: "agent", name: "Agent"), request: "Enlarge it")
            let snapshot = state.agentSnapshot()
            _ = try state.commitExternalAgent(ProjectAgentCandidate(model: changed, preview: newer, colorChanges: []), taskID: id, artifactID: "candidate",
                                              expectedStateToken: snapshot.stateToken, key: id.uuidString, snapshot: snapshot)
        }
        state.newProjectWithSubmittedRequest()
        let first = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: parts), parts: parts)
        state.revisions = [first]
        state.selectedRevisionID = first.id
        XCTAssertTrue(state.loadStoredRevision())
        let exports: [(String, [Double], [Double], () throws -> Void)] = [
            ("design", [24, 30], [36, 40], { state.exportSTEP() }),
            ("selection", [30], [40], { state.selectPartNodes(["second"]); state.exportSelectedPartsSTEP() }),
            ("row", [24], [36], { state.exportPartsSTEP(in: try XCTUnwrap(state.partTree.flatMap(\.flattened).first { $0.id == "first" })) }),
        ]
        for (name, shown, committed, export) in exports {
            state.selectRevision(first.id)
            let url = fixture.directory.appendingPathComponent("\(name).step"), previous = Data("previous export".utf8)
            state.runExportPanel = { _ in url }
            try export()
            try await finish(state, expecting: url)
            try await assertVolumes(shown, in: url)

            try previous.write(to: url)
            state.runExportPanel = { _ in
                do { try commit() } catch { XCTFail("\(name): \(error)") }
                return url
            }
            try export()
            XCTAssertFalse(state.isWorking, name)
            XCTAssertEqual(state.error, "“\(name).step” was not exported because the design changed in the meantime. Export it again to save the design as it is now.")
            XCTAssertEqual(try Data(contentsOf: url), previous, name)

            state.runExportPanel = { _ in url }
            try export()
            try await finish(state, expecting: url)
            try await assertVolumes(committed, in: url)
            XCTAssertEqual(state.notice, "STEP exported · \(name).step")
        }
    }

    /// Closing or a save can bring in another version of the design while an
    /// export is under way.
    @MainActor
    func testAnExportUnderWayFinishesWhenAnotherVersionShows() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts)
        let first = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: parts), parts: parts)
        let shown = BoxPreview.make([[0, 0, 0, 9, 9, 9]], path: fixture.directory.appendingPathComponent("shown.step").path)
        let second = ProjectRevision(model: .bracket, preview: shown)
        var replayed = fixture.preview
        replayed.stepPath = fixture.directory.appendingPathComponent("unregistered.step").path
        replayed.brepPath = nil
        replayed.buildArtifacts = nil
        for (name, preview) in [("built", fixture.preview), ("replayed", replayed)] {
            for removed in [false, true] {
                var exported = first
                exported.preview = preview
                state.revisions = [exported, second]
                state.selectedRevisionID = first.id
                XCTAssertTrue(state.loadStoredRevision())
                state.notice = nil
                let url = fixture.directory.appendingPathComponent("\(name) \(removed).step")
                state.exportSTEP(to: url)
                if removed { state.revisions = [second] }
                state.selectedRevisionID = second.id
                let deadline = ContinuousClock.now + .seconds(60)
                while state.notice == nil, state.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNil(state.error, name)
                XCTAssertEqual(state.notice, "STEP exported · \(url.lastPathComponent)")
                XCTAssertFalse(state.isWorking, name)
                XCTAssertEqual(state.activity, "Ready", name)
                try await assertVolumes([24, 30], in: url)
                XCTAssertEqual(state.selectedRevisionID, second.id)
                XCTAssertTrue(state.loadStoredRevision())
                XCTAssertEqual(state.mesh?.stepPath, shown.stepPath, "The export never shows its own version again.")
            }
        }
    }

    /// Even when the user confirms it: the save panel doesn't say what is there.
    @MainActor
    func testAnExportNeverReplacesADesignOrAFolderOfOtherFiles() async throws {
        try requireRuntime()
        guard NSSavePanel.perform(NSSelectorFromString("savePanel")) != nil else { throw XCTSkip("Save panels are unavailable.") }
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts), manager = FileManager.default
        state.newProjectWithSubmittedRequest()
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: parts), parts: parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        state.messages.append(ChatMessage(role: "user", content: "Keep this"))
        await state.prepareToQuit()
        let own = try XCTUnwrap(state.projectURL), closed = fixture.directory.appendingPathComponent("Closed.lad", isDirectory: true)
        try manager.copyItem(at: own, to: closed)
        let folder = fixture.directory.appendingPathComponent("Photos.step", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("lid.jpg"))
        let flat = try XCTUnwrap(state.mesh?.topology?.faces.first { $0.type == "PLANE" }?.id)

        for (target, message) in [(own, "is the name of a design."), (closed, "is the name of a design."), (folder, "contains other files.")] {
            let paths = try manager.subpathsOfDirectory(atPath: target.path).sorted()
            for (kind, individual, export) in [("parts", true, { state.exportSTEP() }), ("design", false, { state.exportSTEP() }),
                                               ("face", false, { state.exportFaceDXF(flat) })] as [(String, Bool, () -> Void)] {
                let context = "\(kind) onto \(target.lastPathComponent)"
                let refusal = "“\(target.lastPathComponent)” \(!individual && target == folder ? "is a folder." : message) Choose another name for the export."
                state.runExportPanel = { panel in
                    let box = panel.accessoryView?.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.first { $0.title == "Export individual parts" }
                    if let box, (box.state == .on) != individual { box.performClick(nil) }
                    // The panel stays open with the refusal. Whatever it returns is checked again.
                    XCTAssertEqual(Self.refusal(of: target, in: panel), refusal, context)
                    XCTAssertNil(Self.refusal(of: target.deletingLastPathComponent().appendingPathComponent("New"), in: panel), context)
                    return target
                }
                export()
                let deadline = ContinuousClock.now + .seconds(60)
                while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(state.error, "Export failed. \(refusal)", context)
                XCTAssertNil(state.notice, context)
                XCTAssertEqual(try manager.subpathsOfDirectory(atPath: target.path).sorted(), paths, context)
            }
        }
        XCTAssertEqual(try ProjectStore.read(from: own, caching: false).messages.last?.content, "Keep this")
        XCTAssertEqual(try ProjectStore.read(from: closed, caching: false).messages.last?.content, "Keep this")
    }

    @MainActor
    private static func refusal(of url: URL, in panel: NSSavePanel) -> String? {
        do { try (panel.delegate as? SavePanelPresentation)?.panel(panel, validate: url); return nil }
        catch { return (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String }
    }

    @MainActor
    func testAStoppedExportSaysNothing() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let state = fixture.state, parts = try XCTUnwrap(fixture.preview.parts)
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview, partLayout: PartLayout(nodes: parts), parts: parts)
        state.revisions = [revision]
        state.selectedRevisionID = revision.id
        XCTAssertTrue(state.loadStoredRevision())
        let url = fixture.directory.appendingPathComponent("stopped.step")
        state.exportSTEP(to: url)
        try await Task.sleep(for: .milliseconds(20))
        state.cancel()
        XCTAssertFalse(state.isWorking)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(state.error)
        XCTAssertNil(state.notice)
        XCTAssertEqual(state.activity, "Ready")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testFullRecolorResetAndSubsetExportsUseCurrentRGBInsteadOfStaleRevisionSTEP() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let parts = try XCTUnwrap(fixture.preview.parts)
        let revision = ProjectRevision(model: fixture.model, preview: fixture.preview,
            partLayout: PartLayout(nodes: parts), parts: parts, partColors: ["first": red, "second": green])
        fixture.state.revisions = [revision]
        fixture.state.selectedRevisionID = revision.id
        XCTAssertTrue(fixture.state.loadStoredRevision())
        XCTAssertTrue(fixture.state.canExport)

        let full = fixture.directory.appendingPathComponent("current.step")
        try await export(fixture.state, to: full)
        XCTAssertNotEqual(try Data(contentsOf: full), fixture.staleSTEP,
                          "A valid but stale session STEP must not bypass current RGB export.")
        var exported = try await readParts(full)
        XCTAssertEqual(exported.count, 2)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: red, in: exported)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)
        XCTAssertEqual(fixture.state.mesh?.brepPath, fixture.preview.brepPath,
                       "A retained host-owned preview can be exported by another engine without replaying its program.")

        fixture.state.setPartColor(blue, for: "first")
        let recolored = fixture.directory.appendingPathComponent("recolored.step")
        try await export(fixture.state, to: recolored)
        exported = try await readParts(recolored)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: blue, in: exported)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)

        fixture.state.setPartColor(PartColorChoice(hue: nil, opacity: 0.4), for: "first")
        let translucent = fixture.directory.appendingPathComponent("translucent.step")
        try await export(fixture.state, to: translucent)
        exported = try await readParts(translucent)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4],
                       color: PartColor(red: blue.red, green: blue.green, blue: blue.blue, alpha: 0.4), in: exported)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)

        fixture.state.setPartColor(nil, for: "first")
        let neutral = fixture.directory.appendingPathComponent("neutral.step")
        try await export(fixture.state, to: neutral)
        exported = try await readParts(neutral)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4],
                       color: PartColorState.defaultFinish, in: exported)
        XCTAssertEqual(fixture.state.partColorSelection(for: "first"), PartColorSelection([PartColorState.defaultFinish]))

        let second = try XCTUnwrap(fixture.state.partTree.flatMap(\.flattened).first { $0.id == "second" })
        let subset = fixture.directory.appendingPathComponent("selected.step")
        try await export(fixture.state, to: subset, solidIndices: Set(second.solidIndices))
        exported = try await readParts(subset)
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)
        XCTAssertEqual(fixture.state.revisions.map(\.id), [revision.id])
    }

    @MainActor
    func testSubsetReplayRemapsCapturedColorsByStableIDAndKeepsNewerLiveRGB() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let generated = try XCTUnwrap(fixture.preview.parts)
        let count = fixture.preview.solids
        XCTAssertEqual(count, 2)
        func permuted(_ nodes: [PartNode]) -> [PartNode] {
            nodes.map { node in
                var value = node
                value.solidIndices = node.solidIndices.map { count - 1 - $0 }
                if let children = node.children { value.children = permuted(children) }
                return value
            }
        }
        let savedParts = permuted(generated)
        let oldSecond = try XCTUnwrap(savedParts.flatMap(\.flattened).first { $0.id == "second" })
        let freshSecond = try XCTUnwrap(generated.flatMap(\.flattened).first { $0.id == "second" })
        XCTAssertNotEqual(oldSecond.solidIndices, freshSecond.solidIndices)
        let cachedPreview = PreviewMesh(vertices: [], triangles: [], edges: [], bounds: fixture.preview.bounds,
            volume: fixture.preview.volume, area: fixture.preview.area, solids: count, faces: fixture.preview.faces,
            buildSeconds: 0, threads: 2, stepPath: fixture.directory.appendingPathComponent("unregistered.step").path,
            parts: savedParts)
        let revision = ProjectRevision(model: fixture.model, preview: cachedPreview,
            partLayout: PartLayout(nodes: savedParts),
            parts: savedParts, partColors: ["first": red, "second": blue])
        fixture.state.revisions = [revision]
        fixture.state.selectedRevisionID = revision.id
        XCTAssertTrue(fixture.state.loadStoredRevision())
        XCTAssertTrue(fixture.state.canExport)

        let subset = fixture.directory.appendingPathComponent("remapped-snapshot.step")
        fixture.state.exportSTEP(to: subset, solidIndices: Set(oldSecond.solidIndices))
        XCTAssertTrue(fixture.state.isWorking)
        // Export owns its captured RGB. A later edit remains live, while the
        // replay must still map the requested body and captured color by ID.
        fixture.state.setPartColor(green, for: "second")
        try await finish(fixture.state, expecting: subset)
        var exported = try await readParts(subset)
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: blue, in: exported)
        let remapped = try XCTUnwrap(fixture.state.partTree.flatMap(\.flattened).first { $0.id == "second" })
        XCTAssertEqual(remapped.solidIndices, freshSecond.solidIndices)
        XCTAssertEqual(fixture.state.revisions[0].partColors?["second"], green)

        let current = fixture.directory.appendingPathComponent("remapped-current.step")
        try await export(fixture.state, to: current, solidIndices: Set(remapped.solidIndices))
        exported = try await readParts(current)
        XCTAssertEqual(exported.count, 1)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: green, in: exported)
        XCTAssertEqual(fixture.state.revisions.map(\.id), [revision.id])
    }

    @MainActor
    func testAgentExportsColdCurrentOwnershipStagedColorsAndIndependentCandidateSubset() async throws {
        try requireRuntime()
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let generated = try XCTUnwrap(fixture.preview.parts)
        func reversedOwnership(_ nodes: [PartNode]) -> [PartNode] {
            nodes.map { node in
                var value = node
                value.solidIndices = node.solidIndices.map { fixture.preview.solids - 1 - $0 }
                if let children = node.children { value.children = reversedOwnership(children) }
                return value
            }
        }
        var layout = PartLayout(nodes: reversedOwnership(generated))
        try layout.rename("first", to: "Cover")
        let tools = try CADAgentTools(directory: fixture.directory, python: EngineService.defaultPython, threads: 2,
            current: fixture.model, currentPreview: nil, engine: fixture.engine,
            partLayout: layout, partColors: ["first": red, "second": blue])
        defer { tools.cancel() }
        func exported(_ artifactID: String, path: String, indices: [Int]? = nil) async throws -> URL {
            var arguments: [String: Any] = ["artifactID": artifactID, "path": path]
            if let indices { arguments["solidIndices"] = indices }
            let info = try toolContent(try await tools.handle(name: "lad_export_step", arguments: arguments))
            return URL(fileURLWithPath: try XCTUnwrap(info["path"] as? String))
        }

        // No current preview is supplied: export must reconcile old saved
        // ownership against the recipe's freshly generated native order.
        let oldFirst = try XCTUnwrap(reversedOwnership(generated).flatMap(\.flattened).first { $0.id == "first" })
        let coldSubset = try await exported("current", path: "exports/agent-cold-subset.step", indices: oldFirst.solidIndices)
        let coldParts = try await readParts(coldSubset)
        XCTAssertEqual(coldParts.count, 1)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: red, in: coldParts)
        let whole = try await exported("current", path: "exports/agent-current.step")
        let tree = try await stepTree(Data(contentsOf: whole))
        XCTAssertEqual(tree, "\(fixture.model.title){Parts{Cover, Second}}")
        var parts = try await readParts(whole)
        XCTAssertEqual(parts.count, 2)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: red, in: parts)
        try assertPart(at: [22.5, 8, 10.5], volume: 30, bounds: [20, 7, 9, 25, 9, 12], color: blue, in: parts)
        let currentInfo = try toolContent(try await tools.handle(name: "lad_get_part_colors", arguments: [:]))
        let currentFirst = try partItem("first", in: currentInfo)
        let currentIndices = try XCTUnwrap(currentFirst["solidIndices"] as? [Int])
        let expectedIndices = try XCTUnwrap(generated.flatMap(\.flattened).first { $0.id == "first" })
        XCTAssertEqual(currentIndices, expectedIndices.solidIndices)

        _ = try await tools.handle(name: "lad_set_part_colors", arguments: ["changes": [
            ["partID": "first", "color": ["red": green.red, "green": green.green, "blue": green.blue]]
        ]])
        let staged = try await exported("current", path: "exports/agent-green.step", indices: currentIndices)
        parts = try await readParts(staged)
        XCTAssertEqual(parts.count, 1)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: green, in: parts)
        _ = try await tools.handle(name: "lad_set_part_colors", arguments: ["changes": [
            ["partID": "first", "color": NSNull()]
        ]])
        let neutral = try await exported("current", path: "exports/agent-neutral.step", indices: currentIndices)
        parts = try await readParts(neutral)
        XCTAssertEqual(parts.count, 1)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4],
                       color: PartColorState.defaultFinish, in: parts)

        let candidate = """
        result=cq.Assembly(name='Parts', metadata={'lad_id':'parts'})
        result.add(cq.Solid.makeBox(5,2,3), name='Second', loc=cq.Location((20,7,9)), metadata={'lad_id':'second'})
        result.add(cq.Solid.makeBox(2,3,4), name='First', color=cq.Color(0.15,0.25,0.7), metadata={'lad_id':'first'})
        """
        try Data(candidate.utf8).write(to: fixture.directory.appendingPathComponent("candidate.py"))
        let built = try toolContent(try await tools.handle(name: "lad_build", arguments: ["programPath": "candidate.py"]))
        let artifactID = try XCTUnwrap(built["artifactID"] as? String)
        let candidateInfo = try toolContent(try await tools.handle(name: "lad_get_part_colors", arguments: ["artifactID": artifactID]))
        let candidateFirst = try partItem("first", in: candidateInfo)
        let candidateIndices = try XCTUnwrap(candidateFirst["solidIndices"] as? [Int])
        XCTAssertEqual(candidateIndices, [1], "The subset regression must target a higher original native index.")
        _ = try await tools.handle(name: "lad_set_part_colors", arguments: ["artifactID": artifactID, "changes": [
            ["partID": "first", "color": ["red": red.red, "green": red.green, "blue": red.blue]]
        ]])
        let selected = try await exported(artifactID, path: "exports/agent-candidate.step", indices: candidateIndices)
        parts = try await readParts(selected)
        XCTAssertEqual(parts.count, 1)
        try assertPart(at: [1, 1.5, 2], volume: 24, bounds: [0, 0, 0, 2, 3, 4], color: red, in: parts)
        let unchangedCurrent = try toolContent(try await tools.handle(name: "lad_get_part_colors", arguments: [:]))
        let currentColor = try XCTUnwrap(try partItem("first", in: unchangedCurrent)["color"])
        XCTAssertEqual(try JSONDecoder().decode(PartColor.self, from: JSONSerialization.data(withJSONObject: currentColor)),
                       PartColorState.defaultFinish, "A candidate's export color must not mutate current artifact colors.")
    }

    @MainActor
    private func export(_ state: AppState, to url: URL, solidIndices: Set<Int>? = nil) async throws {
        state.exportSTEP(to: url, solidIndices: solidIndices)
        XCTAssertTrue(state.isWorking)
        try await finish(state, expecting: url)
    }

    @MainActor
    private func finish(_ state: AppState, expecting url: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while state.isWorking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(state.isWorking, "The native STEP export must finish.")
        if state.isWorking { state.cancel() }
        XCTAssertNil(state.error)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw LADError.message("No STEP was exported: \(state.error ?? state.activity)")
        }
    }

    @MainActor
    private func assertVolumes(_ expected: [Double], in url: URL, line: UInt = #line) async throws {
        let volumes = try await readParts(url).map(\.volume).sorted()
        XCTAssertEqual(volumes.count, expected.count, line: line)
        for (volume, expected) in zip(volumes, expected) { XCTAssertEqual(volume, expected, accuracy: 1e-6, line: line) }
    }

    private struct ExportedPart: Decodable, Sendable {
        var center: [Double]
        var bounds: [Double]
        var volume: Double
        var color: [Double]?
    }

    private func toolContent(_ result: CADAgentToolResult) throws -> [String: Any] {
        result.metadata
    }

    private func partItem(_ id: String, in info: [String: Any]) throws -> [String: Any] {
        let items = try XCTUnwrap(info["items"] as? [[String: Any]])
        return try XCTUnwrap(items.first { $0["partID"] as? String == id })
    }

    private func assertPart(at center: [Double], volume: Double, bounds: [Double], color: PartColor,
                            in parts: [ExportedPart], file: StaticString = #filePath, line: UInt = #line) throws {
        let part = try XCTUnwrap(parts.min { abs($0.center[0] - center[0]) < abs($1.center[0] - center[0]) }, file: file, line: line)
        for (actual, expected) in zip(part.center, center) { XCTAssertEqual(actual, expected, accuracy: 1e-6, file: file, line: line) }
        for (actual, expected) in zip(part.bounds, bounds) { XCTAssertEqual(actual, expected, accuracy: 1e-6, file: file, line: line) }
        XCTAssertEqual(part.volume, volume, accuracy: 1e-6, file: file, line: line)
        let rgba = try XCTUnwrap(part.color, "The exported placed body must have an XDE color.", file: file, line: line)
        XCTAssertEqual(rgba.count, 4, file: file, line: line)
        for (actual, expected) in zip(rgba, [color.red, color.green, color.blue, color.alpha]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-6, file: file, line: line)
        }
    }

    @MainActor
    private func readParts(_ url: URL) async throws -> [ExportedPart] {
        let python = EngineService.defaultPython
        let helpers = ResourcePaths.root.appendingPathComponent("Engine/tests").path
        return try await Task.detached {
            let script = """
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from test_step_colors import read_xde_parts
            result=[]
            for item in read_xde_parts(sys.argv[2]):
                shape=item['shape']; box=shape.BoundingBox()
                result.append({'center':list(shape.Center().toTuple()),'volume':shape.Volume(),
                    'bounds':[getattr(box,key) for key in ('xmin','ymin','zmin','xmax','ymax','zmax')],
                    'color':item['color']})
            print('LAD_APP_STEP_PARTS='+json.dumps(result))
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-c", script, helpers, url.path]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw LADError.message("Placed STEP color verification failed: " + String(decoding: diagnostic, as: UTF8.self))
            }
            let line = try XCTUnwrap(String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("LAD_APP_STEP_PARTS=") })
            return try JSONDecoder().decode([ExportedPart].self, from: Data(line.dropFirst("LAD_APP_STEP_PARTS=".count).utf8))
        }.value
    }

    private func requireRuntime() throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for AppState STEP color and replay regression tests.")
        }
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        let model: ModelSpec
        let preview: PreviewMesh
        let staleSTEP: Data
        let state: AppState
        let engine: EngineService
        let preferences = TestPreferences()

        init() async throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-AppState-STEP-colors-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            model = ModelSpec(title: "STEP color export fixture", summary: "Two exact bodies with current colors.", units: "mm", script: """
            result=cq.Assembly(name='Parts', metadata={'lad_id':'parts'})
            result.add(cq.Solid.makeBox(2,3,4), name='First', color=cq.Color(0.15,0.25,0.7), metadata={'lad_id':'first'})
            result.add(cq.Solid.makeBox(5,2,3), name='Second', loc=cq.Location((20,7,9)), metadata={'lad_id':'second'})
            """)
            engine = EngineService()
            preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
            let stale = PartColor(red: 0.8, green: 0.1, blue: 0.8)
            staleSTEP = try await engine.exportSTEP(preview, solidColors: [0: stale, 1: stale],
                                                    python: EngineService.defaultPython, threads: 2)
            preferences.defaults.set(2, forKey: "workerThreads")
            state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: directory.appendingPathComponent("autosaves")),
                             defaults: preferences.defaults)
        }

        func cleanUp() {
            state.cancel()
            engine.cancel()
            let paths = Set([preview.stepPath, state.mesh?.stepPath].compactMap { $0 })
            for path in paths where !path.hasPrefix(directory.path) {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
