import Foundation
import XCTest
@testable import LAD

/// The names and IDs the app keeps are the ones the worker builds.
final class PartNamingTests: XCTestCase {
    private struct Cases: Decodable {
        struct Text: Decodable {
            var text: String
            var `repeat`: Int?
            var value: String { String(repeating: text, count: `repeat` ?? 1) }
        }
        struct Rule: Decodable { var accepted: [Text], refused: [Text] }
        var refusedCharacters: [String], acceptedCharacters: [String]
        var names: Rule, ids: Rule
    }

    /// The same cases as the worker's test_part_names.py.
    private func cases() throws -> Cases {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Cases.self, from: Data(contentsOf: root.appendingPathComponent("Engine/tests/part-name-cases.json")))
    }

    private func characters(_ ranges: [String]) throws -> Set<Unicode.Scalar> {
        try Set(ranges.flatMap { range in
            let ends = try range.components(separatedBy: "..").map { try XCTUnwrap(UInt32($0, radix: 16)) }
            return (ends[0]...ends[ends.count - 1]).compactMap(Unicode.Scalar.init)
        })
    }

    private func hierarchy(id: String = "part", name: String = "Part") throws {
        try ProjectStore.validatePartHierarchy([PartNode(id: id, name: name, solidIndices: [0])], solidCount: 1)
    }

    private func motion(joint: String = "joint", name: String = "Joint", connector: String = "a", part: String = "arm") throws {
        let motion = AssemblyMotion(grounded: ["base"], connectors: [.init(id: connector, part: "base", origin: [0, 0, 0]),
                                                                    .init(id: "z", part: part, origin: [0, 0, 0])],
                                    joints: [.init(id: joint, name: name, type: .revolute, parent: connector, child: "z")])
        _ = try motion.solve(parts: [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: part, name: "Arm", solidIndices: [1])])
    }

    /// A request that names a part and a joint everywhere its view can.
    private func request(id: String = "part", name: String = "Part") throws {
        let part = ProjectSelectedPart(partID: id, name: name, path: ["Folder", name], solidIndex: 0)
        let feature = ProjectSelectedFeature(id: CADFeatureID(kind: .face, solidIndex: 0, localIndex: 0), partID: id, partName: name,
                                             partPath: ["Folder", name])
        var view = ProjectRequestView(revisionID: UUID(), parts: [part], features: [feature], jointPositions: [id: 1], hiddenPartIDs: [id],
                                      colorOverrides: [id: PartColor(red: 1, green: 0, blue: 0)])
        view.demonstration = ProjectRequestDemonstration(responseMessageID: UUID(), step: 0,
            highlight: [ProjectDemonstrationHighlightGroup(parts: [part], features: [feature])], ghostedPartIDs: [id],
            dimensions: [ProjectDemonstrationDimension(from: .init(part: part, point: [0, 0, 0]), to: .init(feature: feature, point: [1, 0, 0]),
                                                       value: 1)],
            explodeOffsets: [id: [1, 0, 0]])
        try view.validate()
    }

    func testNamesAndIDsFollowTheSharedCases() throws {
        let cases = try cases()
        for name in cases.names.accepted.map(\.value) {
            XCTAssertNoThrow(try hierarchy(name: name), name.debugDescription)
            XCTAssertNoThrow(try request(name: name), name.debugDescription)
            XCTAssertNoThrow(try motion(name: name), name.debugDescription)
        }
        for name in cases.names.refused.map(\.value) {
            XCTAssertThrowsError(try hierarchy(name: name), name.debugDescription)
            XCTAssertThrowsError(try request(name: name), name.debugDescription)
            XCTAssertThrowsError(try motion(name: name), name.debugDescription)
        }
        for id in cases.ids.accepted.map(\.value) {
            XCTAssertNoThrow(try hierarchy(id: id), id.debugDescription)
            XCTAssertNoThrow(try request(id: id), id.debugDescription)
            XCTAssertNoThrow(try motion(joint: id, connector: id, part: id), id.debugDescription)
        }
        for id in cases.ids.refused.map(\.value) {
            XCTAssertThrowsError(try hierarchy(id: id), id.debugDescription)
            XCTAssertThrowsError(try request(id: id), id.debugDescription)
            for motion in [{ try self.motion(joint: id) }, { try self.motion(connector: id) }, { try self.motion(part: id) }] {
                XCTAssertThrowsError(try motion(), id.debugDescription)
            }
        }
    }

    func testAnAssemblysDuplicatesAndNamesAreToldApart() {
        let duplicates = "The design has duplicate assembly connectors, joints or grounded parts."
        let names = "The design has an assembly connector, joint or part whose name or ID is blank, too long or has characters that names cannot have."
        for (refused, message) in [({ try self.motion(connector: "z") }, duplicates), ({ try self.motion(name: "Lid\u{202E}") }, names),
                                   ({ try self.motion(joint: "\u{200D}") }, names), ({ try self.motion(connector: "a\nb") }, names)] {
            XCTAssertThrowsError(try refused()) { XCTAssertEqual($0.localizedDescription, message) }
        }
    }

    /// Finder gives Korean names in a decomposed form that takes three times the bytes.
    func testALongDecomposedNameAndIDCanBeSentWithARequest() throws {
        let name = String(repeating: "\u{AC01}", count: 160).decomposedStringWithCanonicalMapping
        let id = String(repeating: "\u{AC01}", count: 341).decomposedStringWithCanonicalMapping
        XCTAssertEqual([name.unicodeScalars.count, name.utf8.count, id.utf8.count], [480, 1_440, 3_069])
        XCTAssertNoThrow(try hierarchy(id: id, name: name))
        XCTAssertNoThrow(try request(id: id, name: name))
    }

    func testOnlyTheListedCharactersAreRefused() throws {
        let cases = try cases()
        let refused = try characters(cases.refusedCharacters), accepted = try characters(cases.acceptedCharacters)
        let every = (UInt32(0)...0x10FFFF).compactMap(Unicode.Scalar.init)
        XCTAssertEqual(Set(every.filter { !PartNaming.isName("a\($0)b") }), refused)
        XCTAssertEqual(Set(every.filter { !PartNaming.isID("a\($0)b") }), refused)
        XCTAssertTrue(accepted.allSatisfy { PartNaming.isName("a\($0)b") })
    }

    /// The names a program gives keep their joiners from the build through
    /// colors, motion, exports, saving and opening.
    @MainActor
    func testPartsWithJoinersInTheirNamesWorkEverywhere() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native build.")
        }
        let persian = "نمی\u{200C}خواهم", hindi = "क\u{94D}\u{200D}ष", emoji = "👩\u{200D}🔧 jig", hinge = "लो\u{200D}ला"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-part-names-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let program = """
        motion={'grounded':['name:\(persian)'],'connectors':[{'id':'\(persian)','part':'name:\(persian)','origin':[0,0,0]},
            {'id':'\(hindi)','part':'\(hindi)','origin':[0,0,0]}],
            'joints':[{'id':'\(hinge)','type':'revolute','parent':'\(persian)','child':'\(hindi)','limits':[0,90]}]}
        result=cq.Assembly(name='\(emoji)',metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(2,2,2).translate((-10,0,0)),name='\(persian)')
        result.add(cq.Solid.makeBox(20,2,2),name='\(hindi)',metadata={'lad_id':'\(hindi)'})
        """
        let model = ModelSpec(title: emoji, summary: persian, units: "mm", script: program, sourceName: "\(persian).step")
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let parts = try XCTUnwrap(preview.parts).flatMap(\.flattened).filter { !$0.isGroup }
        XCTAssertEqual(parts.map(\.name), [persian, hindi])
        XCTAssertEqual(parts.map(\.id), ["name:\(persian)", hindi])
        XCTAssertEqual(preview.assemblyMotion?.joints.map(\.name), [hinge])

        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
                                      current: model, currentPreview: preview, engine: engine)
        _ = try await tools.handle(name: "lad_set_part_colors", arguments: ["artifactID": "current", "changes": [
            ["partID": hindi, "color": ["red": 1, "green": 0, "blue": 0]]]])
        XCTAssertEqual(tools.partColorChanges().map(\.partID), [hindi])
        let sweep = try await tools.handle(name: "lad_check_motion", arguments: [
            "joint": hinge, "from": 0, "to": 90, "steps": 2, "pairs": [[hindi, "name:\(persian)"]]]).metadata
        let samples = try XCTUnwrap(sweep["samples"] as? [[String: Any]])
        // The bar from x = 0 to 20 is 8 mm from the block that ends at x = -8;
        // turned a quarter, it covers x = -2 to 0.
        XCTAssertEqual(try samples.map { try XCTUnwrap($0["distances"] as? [Double])[0] }.map { ($0 * 1e6).rounded() / 1e6 }, [8, 6])
        XCTAssertEqual((samples.last?["jointPositions"] as? [String: Double])?[hinge], 90)
        let exported = try await tools.handle(name: "lad_export_step", arguments: ["solidIndices": [1]]).metadata
        /// The name in a STEP file by ISO 10303-21, which has only ASCII and codes.
        func holds(_ name: String, _ step: Data) -> Bool {
            String(decoding: step, as: UTF8.self).contains("'\\X2\\\(name.utf16.map { String(format: "%04X", $0) }.joined())\\X0\\'")
        }
        let step = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(exported["path"] as? String)))
        XCTAssertTrue(holds(hindi, step))
        XCTAssertFalse(holds(persian, step))

        let files = STEPIndividualExport.parts(in: try XCTUnwrap(preview.parts), solidCount: preview.solids)
        XCTAssertEqual(files.map(\.fileName), ["\(persian).step", "\(hindi).step"])
        let data = try await engine.exportSTEPParts(preview, parts: files.map(\.solidIndices),
                                                    names: STEPItem(project: emoji, parts: try XCTUnwrap(preview.parts)),
                                                    python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual([persian, hindi].map { name in data.map { holds(name, $0) } }, [[true, false], [false, true]])
        let folder = root.appendingPathComponent(emoji)
        try STEPIndividualExport.write(data, parts: files, to: folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), files.map(\.fileName).sorted())

        var layout = PartLayout(nodes: try XCTUnwrap(preview.parts))
        try layout.rename(hindi, to: emoji)
        var revision = ProjectRevision(model: model)
        revision.parts = preview.parts
        revision.partLayout = layout
        revision.partColors = [hindi: PartColor(red: 1, green: 0, blue: 0)]
        revision.jointPositions = [hinge: 45]
        revision.name = persian
        var project = LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id)
        project.projectName = persian
        let file = root.appendingPathComponent("\(persian).lad")
        try ProjectStore.write(project, to: file)
        let opened = try XCTUnwrap(ProjectStore.read(from: file).revisions.first)
        XCTAssertEqual(opened.parts, preview.parts)
        XCTAssertEqual(opened.partLayout, layout)
        XCTAssertEqual(opened.partColors?[hindi], PartColor(red: 1, green: 0, blue: 0))
        XCTAssertEqual(opened.jointPositions, [hinge: 45])
        XCTAssertEqual(opened.name, persian)
        XCTAssertEqual(opened.model.sourceName, "\(persian).step")
        XCTAssertEqual(try ProjectStore.read(from: file).projectName, persian)
    }
}
