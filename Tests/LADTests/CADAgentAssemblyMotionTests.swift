import AppKit
import Metal
import XCTest
@testable import LAD

final class CADAgentAssemblyMotionTests: XCTestCase {
    @MainActor
    func testMalformedPoseArgumentsFailBeforeBuildingGeometry() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: nil, currentPreview: nil, engine: EngineService())
        let invalid: [[String: Any]] = [
            ["jointPositions": [1, 2]], ["jointPositions": ["hinge": true]],
            ["jointPositions": ["hinge": "30"]], ["jointPositions": ["hinge": Double.nan]],
            ["jointPositions": ["hinge": 1e10]], ["jointPositions": ["": 30]],
            ["drivingJoint": "hinge"], ["jointPositions": ["hinge": 30], "drivingJoint": "other"]
        ]
        for arguments in invalid {
            do { _ = try await tools.handle(name: "lad_render", arguments: arguments); XCTFail("Invalid pose accepted") }
            catch { XCTAssertTrue(error.localizedDescription.lowercased().contains("joint")) }
        }
    }

    @MainActor
    func testIndependentRenderReportsRequestedPoseWithoutChangingArtifact() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try mesh()
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        let arguments: [String: Any] = ["view": "top", "width": 320, "height": 256]
        let originalResult = try await tools.handle(name: "lad_render", arguments: arguments)
        let original = try content(originalResult)
        let originalPNG = try XCTUnwrap(originalResult.image?.data)
        var positioned = arguments
        positioned["jointPositions"] = ["hinge": 90]
        positioned["drivingJoint"] = "hinge"
        let renderedResult = try await tools.handle(name: "lad_render", arguments: positioned)
        let rendered = try content(renderedResult)
        let positionedPNG = try XCTUnwrap(renderedResult.image?.data)
        XCTAssertEqual((original["jointPositions"] as? [String: Double])?["hinge"], 0)
        XCTAssertEqual((rendered["jointPositions"] as? [String: Double])?["hinge"], 90)
        XCTAssertNotEqual(originalPNG, positionedPNG)
        let summary = try content(try await tools.handle(name: "lad_inspect", arguments: [:]))
        XCTAssertEqual((summary["jointPositions"] as? [String: Double])?["hinge"], 0)
        XCTAssertEqual(summary["bounds"] as? [Double], preview.bounds)
        XCTAssertNil(summary["builtBounds"])
        XCTAssertEqual(preview.assemblyPose?.positions["hinge"], 0)
        XCTAssertTrue(preview.assemblyPose?.solidTransforms.isEmpty ?? false)
    }

    @MainActor
    func testMovedSummaryNamesConstructionBoundsAndExposesAssemblyDefinition() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var preview = try mesh()
        preview.assemblyPose = try XCTUnwrap(preview.assemblyMotion).solve(parts: try XCTUnwrap(preview.parts), positions: ["hinge": 45])
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        let summary = try content(try await tools.handle(name: "lad_inspect", arguments: [:]))
        XCTAssertNotNil(summary["assemblyMotion"])
        XCTAssertEqual((summary["jointPositions"] as? [String: Double])?["hinge"], 45)
        XCTAssertNil(summary["bounds"])
        XCTAssertNil(summary["size"])
        XCTAssertEqual(summary["builtBounds"] as? [Double], preview.bounds)
        XCTAssertEqual(summary["builtSize"] as? [Double], preview.size)
    }

    @MainActor
    func testNativePosedInspectionMeasurementAndExportUseAnalyticGeometry() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let program = """
        motion={'grounded':['base'],'connectors':[
            {'id':'base-pin','part':'base','origin':[0,0,0],'xAxis':[1,0,0],'zAxis':[0,1,0]},
            {'id':'arm-pin','part':'arm','origin':[0,0,0],'xAxis':[1,0,0],'zAxis':[0,1,0]}],
            'joints':[{'id':'hinge','name':'Hinge','type':'revolute','parent':'base-pin','child':'arm-pin','position':45}]}
        result=cq.Assembly(name='Mechanism',metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(2,2,1).translate((-4,-4,-1)),name='Base',metadata={'lad_id':'base'})
        result.add(cq.Solid.makeCylinder(2,5).translate((10,0,0)),name='Rotor',metadata={'lad_id':'arm'})
        """
        let model = ModelSpec(title: "Mechanism", summary: "Revolute assembly", units: "mm", script: program)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
            current: model, currentPreview: preview, engine: engine,
            partColors: ["arm": .init(red: 0.1, green: 0.8, blue: 0.2)])
        let inspected = try content(try await tools.handle(name: "lad_inspect", arguments: ["kind": "parts", "solidIndices": [1], "limit": 1]))
        XCTAssertEqual(inspected["coordinateSpace"] as? String, "currentAssemblyPose")
        let part = try XCTUnwrap((inspected["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(part["partID"] as? String, "arm")
        XCTAssertEqual(part["name"] as? String, "Rotor")
        XCTAssertEqual((part["color"] as? [String: Double])?["green"], 0.8)
        let k = sqrt(0.5)
        let bounds = [8*k, -2, -12*k, 17*k, 2, -3*k]
        assertVector(try XCTUnwrap(part["bounds"] as? [Double]), bounds)

        let vertices = try content(try await tools.handle(name: "lad_inspect", arguments: [
            "kind": "vertices", "solidIndices": [1], "offset": 1, "limit": 1]))
        let vertex = try XCTUnwrap((vertices["items"] as? [[String: Any]])?.first)
        let vertexID = try XCTUnwrap(vertex["id"] as? [String: Any])
        XCTAssertEqual(vertexID["localIndex"] as? Int, 1)
        let original = try XCTUnwrap(preview.topology?.vertices.first { $0.id.solidIndex == 1 && $0.id.localIndex == 1 }).position
        let posedVertex = [(original[0]+original[2])*k, original[1], (original[2]-original[0])*k]
        assertVector(try XCTUnwrap(vertex["position"] as? [Double]), posedVertex)
        // Geometry filters find features where the pose shows them.
        let near = try content(try await tools.handle(name: "lad_inspect", arguments: [
            "kind": "vertices", "near": ["point": posedVertex, "distance": 1e-6]]))
        let found = try XCTUnwrap((near["items"] as? [[String: Any]])?.first)
        XCTAssertEqual((found["id"] as? [String: Any])?["solidIndex"] as? Int, 1)
        XCTAssertEqual((found["id"] as? [String: Any])?["localIndex"] as? Int, 1)
        assertVector(try XCTUnwrap(found["position"] as? [Double]), posedVertex)
        let pair = try content(try await tools.handle(name: "lad_measure", arguments: ["solidIndices": [0, 1]]))
        let owners = try XCTUnwrap(pair["closestFeatures"] as? [[String: Any]])
        XCTAssertEqual(owners.map { $0["partID"] as? String }, ["base", "arm"])

        let measured = try content(try await tools.handle(name: "lad_measure", arguments: ["solidIndices": [1]]))
        let metrics = try XCTUnwrap(measured["metrics"] as? [[String: Any]])
        let centroid = try XCTUnwrap(metrics.first { $0["id"] as? String == "parts:centroid" }?["values"] as? [Double])
        assertVector(centroid, [12.5*k, 0, -7.5*k])
        let exported = try content(try await tools.handle(name: "lad_export_step", arguments: ["solidIndices": [1]]))
        let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(exported["path"] as? String)))
        let readback = try await engine.buildPreview(.init(title: "Readback", summary: "Export validation", units: "mm",
            script: "result=imported_model", sourceSTEP: data), python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(readback.solids, 1)
        assertVector(readback.bounds, [8, -2, 0, 12, 2, 5])
        XCTAssertEqual(preview.assemblyPose?.positions["hinge"], 45)

        var revision = ProjectRevision(model: model, parts: preview.parts)
        revision.jointPositions = ["hinge": 90]
        let historyRoot = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyRoot, withIntermediateDirectories: false)
        let history = try CADAgentTools(directory: historyRoot, python: EngineService.defaultPython, threads: 2,
            current: nil, currentPreview: nil, engine: EngineService(),
            versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: nil))
        let saved = try content(try await history.handle(name: "lad_version", arguments: ["reference": "v1"]))
        let rebuilt = try content(try await history.handle(name: "lad_build", arguments: [
            "programPath": XCTUnwrap(saved["programPath"] as? String), "versionID": revision.id.uuidString]))
        XCTAssertEqual((rebuilt["jointPositions"] as? [String: Double])?["hinge"], 90)
        let historicalParts = try content(try await history.handle(name: "lad_inspect", arguments: [
            "artifactID": XCTUnwrap(rebuilt["artifactID"] as? String), "kind": "parts", "solidIndices": [1]]))
        let historicalPart = try XCTUnwrap((historicalParts["items"] as? [[String: Any]])?.first)
        assertVector(try XCTUnwrap(historicalPart["bounds"] as? [Double]), [0, -2, -12, 5, 2, -8])
        XCTAssertEqual(preview.assemblyPose?.positions["hinge"], 45)
    }

    @MainActor
    func testExportsHaveEveryPartWhereTheProgramBuiltItAtAnyPose() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        /// An arm that turns about the origin and a block, in a folder, that
        /// slides along X. The arm is thicker in the 3D printing version.
        func mechanism(hinge: Double, slide: Double) -> ModelSpec {
            ModelSpec(title: "Mechanism", summary: "A hinge and a slider", units: "mm", script: """
            rail={'origin':[0,30,0],'xAxis':[0,1,0],'zAxis':[1,0,0]}
            motion={'grounded':['base'],'connectors':[
                {'id':'base-pin','part':'base','origin':[0,0,0]},{'id':'arm-pin','part':'arm','origin':[0,0,0]},
                {'id':'base-rail','part':'base',**rail},{'id':'block-rail','part':'block',**rail}],
                'joints':[{'id':'hinge','type':'revolute','parent':'base-pin','child':'arm-pin','position':\(hinge),'limits':[0,90]},
                          {'id':'slide','type':'slider','parent':'base-rail','child':'block-rail','position':\(slide),'limits':[0,50]}]}
            carriage=cq.Assembly(name='Carriage',metadata={'lad_id':'carriage'})
            carriage.add(cq.Solid.makeBox(4,5,6).translate((0,30,0)),name='Block',metadata={'lad_id':'block'})
            result=cq.Assembly(name='Mechanism',metadata={'lad_id':'mechanism','lad_motion':motion})
            result.add(cq.Solid.makeBox(10,10,2).translate((-20,-20,0)),name='Base',metadata={'lad_id':'base'})
            result.add(cq.Solid.makeBox(20,2,4 if lad.print else 3).translate((1,-1,0)),name='Arm',metadata={'lad_id':'arm'})
            result.add(carriage)
            """)
        }
        let built: [(volume: Double, bounds: [Double])] = [
            (200, [-20, -20, 0, -10, -10, 2]), (120, [1, -1, 0, 21, 1, 3]), (120, [0, 30, 0, 4, 35, 6])]
        let engine = EngineService(), python = EngineService.defaultPython
        let colors = ["arm": PartColor(red: 1, green: 0, blue: 0, alpha: 0.5), "block": PartColor(red: 0, green: 0, blue: 1)]
        func tools(_ name: String, current: ModelSpec? = nil, preview: PreviewMesh? = nil,
                   versions: ProjectVersionContext = .empty) throws -> CADAgentTools {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            if let current { try Data(current.script.utf8).write(to: folder.appendingPathComponent("program.py")) }
            return try CADAgentTools(directory: folder, python: python, threads: 2, current: preview == nil ? nil : current,
                currentPreview: preview, engine: engine, versions: versions, partColors: preview == nil ? [:] : colors)
        }
        /// All of a STEP file but its header, which holds the time.
        func export(_ tools: CADAgentTools, _ artifactID: String = "current", _ solids: [Int]? = nil) async throws -> String {
            var arguments: [String: Any] = ["artifactID": artifactID, "path": "exports/\(UUID()).step"]
            if let solids { arguments["solidIndices"] = solids }
            let exported = try content(try await tools.handle(name: "lad_export_step", arguments: arguments))
            let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(exported["path"] as? String)))
            XCTAssertEqual(exported["byteCount"] as? Int, data.count)
            XCTAssertEqual(exported["solidIndices"] as? [Int], solids ?? [0, 1, 2])
            let text = String(decoding: data, as: UTF8.self)
            return String(text[try XCTUnwrap(text.range(of: "DATA;")).upperBound...])
        }
        /// The shapes, names, folders and places in a STEP file, then its
        /// colors. OpenCascade numbers the uses of parts over all files it
        /// writes, and lists colors in any order.
        func comparable(_ step: String) throws -> [String] {
            let step = step.replacingOccurrences(of: "NEXT_ASSEMBLY_USAGE_OCCURRENCE\\('[0-9]+'", with: "NEXT_ASSEMBLY_USAGE_OCCURRENCE(''",
                                                 options: .regularExpression)
            let colors = try XCTUnwrap(step.range(of: "#[0-9]+ = MECHANICAL_DESIGN_GEOMETRIC_PRESENTATION", options: .regularExpression)).lowerBound
            return [String(step[..<colors])] + step[colors...].replacingOccurrences(of: "#[0-9]+|\\s", with: "", options: .regularExpression)
                .components(separatedBy: ";").sorted()
        }
        func assertParts(_ step: String, _ expected: [(volume: Double, bounds: [Double])], line: UInt = #line) async throws {
            let file = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('AUTOMOTIVE_DESIGN'));\nENDSEC;\nDATA;" + step
            let parts = try await engine.buildPreview(.init(title: "Readback", summary: "Exported parts", units: "mm",
                script: "result=imported_model", sourceSTEP: Data(file.utf8)), python: python, threads: 2).topology?.parts ?? []
            XCTAssertEqual(parts.count, expected.count, line: line)
            for (part, expected) in zip(parts, expected) {
                XCTAssertEqual(part.volume, expected.volume, accuracy: 1e-6, line: line)
                assertVector(part.bounds, expected.bounds, line: line)
                assertVector(part.centroid, (0..<3).map { (expected.bounds[$0] + expected.bounds[$0 + 3]) / 2 }, line: line)
            }
        }
        // The same design with every joint at rest.
        let rest = mechanism(hinge: 0, slide: 0), started = mechanism(hinge: 30, slide: 7)
        let still = try await engine.buildPreview(rest, python: python, threads: 2)
        XCTAssertEqual(still.assemblyPose?.solidTransforms, [:])
        let atRest = try tools("rest", current: rest, preview: still)
        let selections = [nil, [1], [2], [1, 2]]
        var expected = [String]()
        for solids in selections { expected.append(try await export(atRest, "current", solids)) }
        try await assertParts(expected[0], built)
        try await assertParts(expected[1], [built[1]])
        try await assertParts(expected[2], [built[2]])

        // The design as the user posed it.
        var posed = try await engine.buildPreview(started, python: python, threads: 2)
        XCTAssertEqual(posed.assemblyPose?.solidTransforms.keys.sorted(), [1, 2])
        posed.assemblyPose = try XCTUnwrap(posed.assemblyMotion).solve(parts: try XCTUnwrap(posed.parts), positions: ["hinge": 90, "slide": 40])
        let current = try tools("current", current: started, preview: posed)
        for (solids, expected) in zip(selections, expected) {
            let step = try await export(current, "current", solids)
            XCTAssertEqual(try comparable(step), try comparable(expected), "The export of \(solids ?? []) must not depend on the pose")
        }
        try await assertParts(export(current), built)
        try await assertParts(export(current, "current", [1]), [built[1]])

        // A new build is at the positions its program starts the joints in,
        // and a saved version at those it was saved with.
        var revision = ProjectRevision(model: started, parts: posed.parts)
        revision.jointPositions = ["hinge": 90, "slide": 40]
        let candidates = try tools("candidates", current: started,
                                   versions: ProjectVersionContext(revisions: [revision], selectedRevisionID: nil))
        for (arguments, hinge) in [([:], 30.0), (["versionID": revision.id.uuidString], 90)] {
            let build = try content(try await candidates.handle(name: "lad_build", arguments: arguments.merging(["programPath": "program.py"]) { $1 }))
            XCTAssertEqual((build["jointPositions"] as? [String: Double])?["hinge"], hinge)
            let id = try XCTUnwrap(build["artifactID"] as? String)
            try await assertParts(export(candidates, id), built)
            try await assertParts(export(candidates, id, [2]), [built[2]])
        }
        let printing = try content(try await candidates.handle(name: "lad_build", arguments: ["programPath": "program.py", "print": true]))
        let printingID = try XCTUnwrap(printing["artifactID"] as? String)
        if MTLCreateSystemDefaultDevice() != nil {
            _ = try await candidates.handle(name: "lad_render", arguments: ["artifactID": printingID, "printLayout": true, "width": 320, "height": 256])
        }
        try await assertParts(export(candidates, printingID), [built[0], (160, [1, -1, 0, 21, 1, 4]), built[2]])
        XCTAssertEqual(posed.assemblyPose?.positions["hinge"], 90)
    }

    @MainActor
    func testAPosedAssemblyReportsWhatItsBuildDoesInItsNewPlace() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Every part but the first turns 45° about Y.
        let program = """
        parts=[cq.Solid.makeCylinder(2,5).translate((-20,0,0)),
               cq.Solid.makeSphere(3,angleDegrees1=-90).translate((10,0,0)),cq.Solid.makeCylinder(2,5).translate((20,0,0)),
               cq.Solid.makeCone(4,0,6).translate((30,0,0)),cq.Solid.makeTorus(5,1).translate((45,0,0)),
               cq.Workplane().box(4,6,8).edges('|Z').fillet(1).val().translate((60,0,0)),
               cq.Workplane().ellipse(5,3).extrude(4).val().translate((75,0,0))]
        names=[f'part{index}' for index in range(len(parts))]
        result=cq.Assembly(name='Mechanism',metadata={'lad_motion':{'grounded':names[:1],
            'connectors':[{'id':name,'part':name,'origin':[0,0,0],'xAxis':[1,0,0],'zAxis':[0,1,0]} for name in names],
            'joints':[{'id':'turn-'+name,'type':'revolute','parent':names[0],'child':name,'position':45} for name in names[1:]]}})
        for name,part in zip(names,parts): result.add(part,name=name,metadata={'lad_id':name})
        """
        let model = ModelSpec(title: "Mechanism", summary: "Every seam", units: "mm", script: program)
        let engine = EngineService()
        let posed = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(posed.assemblyPose?.solidTransforms.keys.sorted(), Array(1...6))
        var built = posed
        built.assemblyPose = nil
        let tools = try [built, posed].enumerated().map { index, preview in
            let folder = root.appendingPathComponent("\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return try CADAgentTools(directory: folder, python: EngineService.defaultPython, threads: 2,
                                     current: model, currentPreview: preview, engine: engine)
        }
        func items(_ arguments: [String: Any]) async throws -> [[[String: Any]]] {
            var pages = [[[String: Any]]]()
            for tools in tools {
                let page = try content(try await tools.handle(name: "lad_inspect", arguments: arguments.merging(["limit": 500]) { $1 }))
                XCTAssertEqual(page["hasMore"] as? Bool, false)
                pages.append(try XCTUnwrap(page["items"] as? [[String: Any]]))
            }
            return pages
        }
        let k = sqrt(0.5)
        func turned(_ vector: [Double], of solid: Int) -> [Double] {
            solid == 0 ? vector : [(vector[0] + vector[2]) * k, vector[1], (vector[2] - vector[0]) * k]
        }
        let moving: Set = ["position", "center", "startPoint", "endPoint", "centroid", "normal", "axis", "direction"]
        var seams = [String: [Int]]()
        for kind in ["vertices", "edges", "faces", "parts"] {
            let pages = try await items(["kind": kind])
            XCTAssertEqual(pages[0].count, pages[1].count)
            XCTAssertFalse(pages[0].isEmpty)
            for (before, after) in zip(pages[0], pages[1]) {
                let id = before["id"] as? [String: Any], label = "\(kind) \(id ?? [:])"
                let solid = try XCTUnwrap(id?["solidIndex"] as? Int ?? before["solidIndex"] as? Int)
                XCTAssertEqual(before.keys.sorted(), after.keys.sorted(), label)
                for (key, value) in before where key != "bounds" {
                    if let vector = value as? [Double], moving.contains(key) {
                        assertVector(try XCTUnwrap(after[key] as? [Double]), turned(vector, of: solid))
                    } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                        XCTAssertEqual(try XCTUnwrap(after[key] as? Double), number.doubleValue, accuracy: 1e-9 * max(1, number.doubleValue), "\(label) \(key)")
                    } else {
                        XCTAssertEqual(value as? NSObject, after[key] as? NSObject, "\(label) \(key)")
                    }
                }
                if after["seam"] as? Bool == true { seams[kind, default: []].append(solid) }
            }
            if kind == "parts" {
                // A ball's bounds are its center and radius at every pose.
                let ball = try XCTUnwrap(pages[1][1]["bounds"] as? [Double]), center = turned([10, 0, 0], of: 1)
                assertVector(ball, center.map { $0 - 3 } + center.map { $0 + 3 })
            }
        }
        // One seam each, but two on the torus, and where nothing else meets
        // it, the seam's ends: a ball's poles, a cone's apex, a torus' corner.
        XCTAssertEqual(seams, ["edges": [0, 1, 2, 3, 4, 4, 6], "vertices": [1, 1, 3, 4]])
        // A filtered page, nearest first, keeps them too.
        let near = try await items(["kind": "edges", "solidIndices": [2], "types": ["LINE"],
                                    "near": ["point": turned([22, 0, 1], of: 2), "distance": 100]])
        XCTAssertEqual(near[1].map { $0["seam"] as? Bool }, [true])

        // Naming a feature twice measures it once, posed or not, and says so.
        func feature(_ kind: String, _ solid: Int, _ local: Int) -> [String: Any] { ["kind": kind, "solidIndex": solid, "localIndex": local] }
        func measure(_ features: [[String: Any]]) async throws -> [(ids: [String], values: [String: [Double]], note: String?)] {
            var reports = [(ids: [String], values: [String: [Double]], note: String?)]()
            for tools in tools {
                let report = try content(try await tools.handle(name: "lad_measure", arguments: ["features": features]))
                let listed = try XCTUnwrap(report["features"] as? [[String: Any]])
                let metrics = try XCTUnwrap(report["metrics"] as? [[String: Any]])
                reports.append((listed.map { "\($0["kind"]!):\($0["solidIndex"]!):\($0["localIndex"]!)" },
                                Dictionary(uniqueKeysWithValues: metrics.map { ($0["id"] as! String, $0["values"] as! [Double]) }),
                                report["note"] as? String))
            }
            return reports
        }
        let ball = feature("face", 1, 0), slab = feature("face", 0, 0)
        for (features, ids) in [([ball, ball], ["face:1:0"]), ([ball, slab, ball], ["face:1:0", "face:0:0"]), ([ball, slab], ["face:1:0", "face:0:0"])] {
            let reports = try await measure(features)
            for report in reports {
                XCTAssertEqual(report.ids, ids)
                XCTAssertEqual(try XCTUnwrap(report.values["face:1:0:area"]?.first), 36 * .pi, accuracy: 1e-9)
                XCTAssertEqual(report.values["pair:distance"] != nil, ids.count == 2)
                XCTAssertEqual(report.note != nil, features.count > ids.count)
            }
            XCTAssertEqual(reports[0].values.keys.sorted(), reports[1].values.keys.sorted())
        }
        // A feature that does not exist is named alike too.
        for tools in tools {
            do {
                _ = try await tools.handle(name: "lad_measure", arguments: ["features": [ball, feature("edge", 1, 99)]])
                XCTFail("The missing feature must be refused")
            } catch { XCTAssertEqual(error.localizedDescription, "‘edge:1:99’ is not a feature of this artifact.") }
        }
    }

    @MainActor
    func testRendersAndDemonstrationsKeepAClosedMechanismInItsConfiguration() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let linkage = PlanarLinkage.sliderCrank(at: 0)
        var preview = try mesh()
        let vertices = preview.vertices, triangles = preview.triangles
        preview.vertices += vertices; preview.triangles += triangles.map { $0.map { $0 + vertices.count } }
        preview.triangleSolids = preview.triangles.indices.map { $0 / 12 }
        preview.solids = 4; preview.parts = linkage.parts
        preview.assemblyMotion = linkage.motion
        preview.assemblyPose = try linkage.motion.solve(parts: linkage.parts)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        func assertCrank(_ report: [String: Any], _ crank: Double, line: UInt = #line) throws {
            let positions = try XCTUnwrap(report["jointPositions"] as? [String: Double], line: line)
            XCTAssertEqual(try XCTUnwrap(positions["crank"]), crank, accuracy: 1e-6, line: line)
            XCTAssertEqual(try XCTUnwrap(positions["slide"]), PlanarLinkage.pistonX(crank) - 70, accuracy: 1e-6, line: line)
        }
        for crank in [120.0, 180, -200] {
            for driving in ["crank", nil] {
                var arguments: [String: Any] = ["view": "top", "width": 320, "height": 256, "jointPositions": ["crank": crank]]
                arguments["drivingJoint"] = driving
                try assertCrank(try content(try await tools.handle(name: "lad_render", arguments: arguments)), crank)
            }
        }
        let staged = try content(try await tools.handle(name: "lad_demonstrate", arguments: ["title": "The crank turns", "steps": [
            ["jointPositions": ["crank": 120], "drivingJoint": "crank"], ["jointPositions": ["crank": 300]], ["jointPositions": ["crank": 0]]] as [[String: Any]]]))
        let steps = try XCTUnwrap(staged["steps"] as? [[String: Any]])
        for (step, crank) in zip(steps, [120.0, 300, 0]) { try assertCrank(step, crank) }
    }

    @MainActor
    func testMotionSweepOfAClosedMechanismStartsInTheConfigurationShown() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        // A stop 10 beyond the end of the piston's travel, which its mirror image is far from.
        let program = """
        def pin(name,part,x,axis=(0,0,1)):
            return {'id':name,'part':part,'origin':[x,0,0],'xAxis':[1,0,0] if axis[2] else [0,1,0],'zAxis':list(axis)}
        motion={'grounded':['frame'],'connectors':[pin('a0','frame',0),pin('a1','crank',0),pin('b0','crank',20),pin('b1','rod',20),
            pin('c0','rod',70),pin('c1','piston',70),pin('d0','frame',70,(1,0,0)),pin('d1','piston',70,(1,0,0))],
            'joints':[{'id':'crank','type':'revolute','parent':'a0','child':'a1'},{'id':'pin','type':'revolute','parent':'b0','child':'b1'},
                      {'id':'wrist','type':'revolute','parent':'c0','child':'c1'},{'id':'slide','type':'slider','parent':'d0','child':'d1'}]}
        result=cq.Assembly(metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(2,2,2).translate((80,-1,-1)),name='Stop',metadata={'lad_id':'frame'})
        result.add(cq.Solid.makeBox(20,2,1).translate((0,-1,2)),name='Crank',metadata={'lad_id':'crank'})
        result.add(cq.Solid.makeBox(50,2,1).translate((20,-1,4)),name='Rod',metadata={'lad_id':'rod'})
        result.add(cq.Solid.makeBox(2,2,2).translate((68,-1,-1)),name='Piston',metadata={'lad_id':'piston'})
        """
        let model = ModelSpec(title: "Piston", summary: "Closed sweep", units: "mm", script: program)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
            current: model, currentPreview: preview, engine: engine)
        let report = try content(try await tools.handle(name: "lad_check_motion", arguments: [
            "joint": "crank", "from": -180, "to": 180, "steps": 13, "pairs": [["piston", "frame"]]]))
        XCTAssertEqual(report["unreachablePositions"] as? [Double], [])
        let samples = try XCTUnwrap(report["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.count, 13)
        for (index, sample) in samples.enumerated() {
            let piston = PlanarLinkage.pistonX(-180 + 30 * Double(index))
            XCTAssertEqual(try XCTUnwrap((sample["jointPositions"] as? [String: Double])?["slide"]), piston - 70, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(sample["distances"] as? [Double])[0], 80 - piston, accuracy: 1e-5)
        }
        XCTAssertEqual(try XCTUnwrap((report["pairs"] as? [[String: Any]])?.first?["minimumDistance"] as? Double), 10, accuracy: 1e-6)
    }

    @MainActor
    func testCoupledFollowersAndInvalidSweepsFailBeforeNativeWork() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var preview = try mesh()
        let parts = (preview.parts ?? []) + [PartNode(id: "wheel", name: "Wheel", solidIndices: [2])]
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "base-pin", part: "base", origin: [0, 0, 0]), .init(id: "arm-pin", part: "arm", origin: [0, 0, 0]),
            .init(id: "base-wheel", part: "base", origin: [0, 0, 0]), .init(id: "wheel-pin", part: "wheel", origin: [0, 0, 0])
        ], joints: [
            .init(id: "hinge", name: "Arm", type: .revolute, parent: "base-pin", child: "arm-pin", limits: [-180, 180]),
            .init(id: "spin", name: "Wheel", type: .revolute, parent: "base-wheel", child: "wheel-pin")
        ], couplings: [.linear(id: "belt", driver: "hinge", follower: "spin", ratio: 2)])
        preview.parts = parts; preview.solids = 3
        preview.assemblyMotion = motion
        preview.assemblyPose = try motion.solve(parts: parts)
        let tools = try CADAgentTools(directory: root, python: "/missing/python", threads: 1,
            current: .bracket, currentPreview: preview, engine: EngineService())
        let summary = try content(try await tools.handle(name: "lad_inspect", arguments: [:]))
        let definition = try XCTUnwrap(summary["assemblyMotion"] as? [String: Any])
        XCTAssertEqual((definition["couplings"] as? [[String: Any]])?.first?["follower"] as? String, "spin")
        let sweep: [String: Any] = ["joint": "hinge", "from": 0, "to": 90, "pairs": [["arm", "wheel"]]]
        let invalid: [(String, [String: Any], String)] = [
            ("lad_render", ["jointPositions": ["spin": 10]], "follows Arm"),
            ("lad_check_motion", sweep.merging(["joint": "spin"]) { $1 }, "follows Arm"),
            ("lad_check_motion", sweep.merging(["jointPositions": ["spin": 1]]) { $1 }, "follows Arm"),
            ("lad_check_motion", sweep.merging(["joint": "missing"]) { $1 }, "movable joint"),
            ("lad_check_motion", sweep.filter { $0.key != "joint" }, "joint"),
            ("lad_check_motion", sweep.merging(["from": Double.nan]) { $1 }, "from"),
            ("lad_check_motion", sweep.merging(["to": true]) { $1 }, "to"),
            ("lad_check_motion", sweep.merging(["steps": 1]) { $1 }, "range"),
            ("lad_check_motion", sweep.merging(["steps": 362]) { $1 }, "range"),
            ("lad_check_motion", sweep.merging(["pairs": []]) { $1 }, "pairs"),
            ("lad_check_motion", sweep.merging(["pairs": [["arm"]]]) { $1 }, "two different"),
            ("lad_check_motion", sweep.merging(["pairs": [["arm", "arm"]]]) { $1 }, "two different"),
            ("lad_check_motion", sweep.merging(["pairs": [["arm", "missing"]]]) { $1 }, "not a physical part"),
            ("lad_check_motion", sweep.merging(["extra": 1]) { $1 }, "unsupported")
        ]
        for (tool, arguments, expected) in invalid {
            do {
                _ = try await tools.handle(name: tool, arguments: arguments)
                XCTFail("\(tool) accepted \(arguments)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), "\(error.localizedDescription) lacks \(expected)")
            }
        }
    }

    /// The agent wrote the samples itself, and the instructions ask for one
    /// every half degree. The artifact's metadata file still lists them, also
    /// for an agent that did not write them.
    @MainActor
    func testResultsDescribeCouplingTablesWithoutTheirSamples() async throws {
        let fixture = try DemonstrationToolFixture(coupled: true)
        defer { fixture.remove() }
        let samples = (0...720).map { index -> [Double] in
            let angle = Double(index) / 2
            return [angle, 4 - 6 * cos(angle * .pi / 180)]
        }
        var preview = fixture.preview
        preview.assemblyMotion?.couplings = [.table(id: "cam", driver: "slide", follower: "swing", samples: samples, period: 360, advance: 0),
                                             .linear(id: "belt", driver: "slide", follower: "swing", ratio: -2)]
        let tools = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
                                      currentPreview: preview, engine: EngineService(), partLayout: PartLayout(nodes: fixture.parts))
        try CADAgentWorkspace(directory: fixture.directory).write(Data(fixture.model.script.utf8), path: "candidate.py")
        for (name, arguments) in [("lad_inspect", [:]), ("lad_validate", [:]), ("lad_build", ["programPath": "candidate.py"])] {
            let result = try await tools.handle(name: name, arguments: arguments)
            let motion = try XCTUnwrap(result.metadata["assemblyMotion"] as? [String: Any], name)
            let couplings = try XCTUnwrap(motion["couplings"] as? [[String: Any]], name)
            XCTAssertEqual(couplings[0] as NSDictionary, ["id": "cam", "type": "table", "driver": "slide", "follower": "swing", "period": 360,
                "advance": 0, "sampleCount": 721, "driverRange": [0, 360], "followerRange": [-2, 10]] as NSDictionary, name)
            XCTAssertEqual(couplings[1] as NSDictionary, ["id": "belt", "type": "linear", "driver": "slide", "follower": "swing", "ratio": -2,
                                                          "offset": 0] as NSDictionary, name)
            XCTAssertLessThan(result.text.utf8.count, 2_500, "\(name) repeats the samples.")

            XCTAssertEqual(motion["samples"] as? String, "The file at metadataPath lists the samples of the coupling tables.", name)
            let file = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(result.metadata["metadataPath"] as? String)))
            let complete = try XCTUnwrap(JSONSerialization.jsonObject(with: file) as? [String: Any])
            let listed = try JSONDecoder().decode(AssemblyMotion.self, from: JSONSerialization.data(withJSONObject: XCTUnwrap(complete["assemblyMotion"])))
            XCTAssertEqual(listed, preview.assemblyMotion, name)
        }

        // Without a table there is nothing to look up.
        preview.assemblyMotion?.couplings.removeFirst()
        let linear = try CADAgentTools(directory: fixture.directory, python: "/missing/python", threads: 1, current: fixture.model,
                                       currentPreview: preview, engine: EngineService(), partLayout: PartLayout(nodes: fixture.parts))
        let motion = try await linear.handle(name: "lad_inspect", arguments: [:]).metadata["assemblyMotion"] as? [String: Any]
        XCTAssertEqual(motion.map { Set($0.keys) }, ["grounded", "connectors", "joints", "couplings"])
    }

    @MainActor
    func testMotionSweepReportsExactClearanceContactInterferenceAndCoupledJoints() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let program = """
        motion={'grounded':['post'],'connectors':[
            {'id':'post-pin','part':'post','origin':[0,0,0]},{'id':'arm-pin','part':'arm','origin':[0,0,0]},
            {'id':'post-wheel','part':'post','origin':[0,-30,0]},{'id':'wheel-pin','part':'wheel','origin':[0,-30,0]}],
            'joints':[{'id':'hinge','name':'Arm','type':'revolute','parent':'post-pin','child':'arm-pin','limits':[0,90]},
                      {'id':'spin','name':'Wheel','type':'revolute','parent':'post-wheel','child':'wheel-pin'}],
            'couplings':[{'id':'belt','type':'linear','driver':'hinge','follower':'spin','ratio':-2}]}
        result=cq.Assembly(name='Mechanism',metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(2,2,2).translate((10,5,0)),name='Post',metadata={'lad_id':'post'})
        result.add(cq.Solid.makeBox(20,2,2).translate((0,-1,0)),name='Arm',metadata={'lad_id':'arm'})
        result.add(cq.Solid.makeCylinder(3,2).translate((0,-30,0)),name='Wheel',metadata={'lad_id':'wheel'})
        """
        let model = ModelSpec(title: "Mechanism", summary: "Coupled sweep", units: "mm", script: program)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        XCTAssertEqual(preview.assemblyMotion?.couplings.first?.ratio, -2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
            current: model, currentPreview: preview, engine: engine)
        let report = try content(try await tools.handle(name: "lad_check_motion", arguments: [
            "joint": "hinge", "from": 0, "to": 90, "steps": 19, "pairs": [["arm", "post"], ["arm", "wheel"]]]))
        XCTAssertEqual(report["positionUnit"] as? String, "°")
        XCTAssertEqual(report["unreachablePositions"] as? [Double], [])
        let samples = try XCTUnwrap(report["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.count, 19)
        let first = try XCTUnwrap(samples.first), last = try XCTUnwrap(samples.last)
        XCTAssertEqual(try XCTUnwrap(first["distances"] as? [Double])[0], 4, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(last["distances"] as? [Double])[0], 9, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap((last["jointPositions"] as? [String: Double])?["spin"]), -180, accuracy: 1e-9)
        let pairs = try XCTUnwrap(report["pairs"] as? [[String: Any]])
        XCTAssertEqual(pairs[0]["parts"] as? [String], ["arm", "post"])
        XCTAssertEqual(try XCTUnwrap(pairs[0]["minimumDistance"] as? Double), 0, accuracy: 1e-9)
        let interference = try XCTUnwrap(pairs[0]["interferencePositions"] as? [Double])
        XCTAssertFalse(interference.isEmpty)
        XCTAssertTrue(interference.allSatisfy { (10...50).contains($0) }, "\(interference)")
        XCTAssertGreaterThan(try XCTUnwrap(pairs[0]["maximumOverlapVolume"] as? Double), 0)
        let closest = try XCTUnwrap(pairs[0]["closestFeatures"] as? [[String: Any]])
        XCTAssertEqual(closest.map { $0["partID"] as? String }, ["arm", "post"])
        let overlap = try XCTUnwrap(pairs[0]["interferenceFeatures"] as? [[[String: Any]]])
        XCTAssertEqual(overlap.map { Set($0.compactMap { $0["partID"] as? String }) }, [["arm"], ["post"]])
        XCTAssertTrue(overlap.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0["kind"] as? String == "face" } })
        XCTAssertTrue(interference.contains(try XCTUnwrap(pairs[0]["interferenceFeaturesAt"] as? Double)))
        XCTAssertNil(pairs[1]["interferenceFeatures"])
        XCTAssertEqual(try XCTUnwrap(pairs[1]["minimumDistance"] as? Double), 26, accuracy: 1e-6)
        XCTAssertEqual(pairs[1]["interferencePositions"] as? [Double], [])
        XCTAssertEqual(preview.assemblyPose?.positions["hinge"], 0)
    }

    @MainActor
    func testMotionSweepsReachBothEndsOfFractionalLimitsAndNothingBeyondThem() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for native assembly tool integration.")
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The block is 3 mm from the stop. The follower ends its travel with
        // it, but 0.8 * 0.1 is a rounding step above 0.08.
        XCTAssertGreaterThan(0.8 * 0.1, 0.08)
        let program = """
        def rail(name,part,y): return {'id':name,'part':part,'origin':[0,y,0],'xAxis':[0,1,0],'zAxis':[1,0,0]}
        motion={'grounded':['stop'],'connectors':[rail('a0','stop',0),rail('a1','block',0),rail('b0','stop',10),rail('b1','follower',10)],
            'joints':[{'id':'slide','name':'Slide','type':'slider','parent':'a0','child':'a1','limits':[-0.4,0.8]},
                      {'id':'follow','type':'slider','parent':'b0','child':'b1','limits':[-0.04,0.08]}],
            'couplings':[{'id':'lever','type':'linear','driver':'slide','follower':'follow','ratio':0.1}]}
        result=cq.Assembly(metadata={'lad_motion':motion})
        result.add(cq.Solid.makeBox(2,2,2).translate((5,0,0)),name='Stop',metadata={'lad_id':'stop'})
        result.add(cq.Solid.makeBox(2,2,2),name='Block',metadata={'lad_id':'block'})
        result.add(cq.Solid.makeBox(2,2,2).translate((0,10,0)),name='Follower',metadata={'lad_id':'follower'})
        """
        let model = ModelSpec(title: "Slide", summary: "Fractional limits", units: "mm", script: program)
        let engine = EngineService()
        let preview = try await engine.buildPreview(model, python: EngineService.defaultPython, threads: 2)
        let tools = try CADAgentTools(directory: root, python: EngineService.defaultPython, threads: 2,
            current: model, currentPreview: preview, engine: engine)
        func sweep(_ from: Double, _ to: Double, steps: Int) async throws -> (positions: [Double], unreachable: [Double], minimumAt: Double) {
            let report = try content(try await tools.handle(name: "lad_check_motion", arguments: [
                "joint": "slide", "from": from, "to": to, "steps": steps, "pairs": [["block", "stop"]]]))
            let samples = try XCTUnwrap(report["samples"] as? [[String: Any]])
            let positions = try samples.map { try XCTUnwrap($0["position"] as? Double) }
            for (position, sample) in zip(positions, samples) {
                XCTAssertEqual(try XCTUnwrap(sample["distances"] as? [Double])[0], 3 - position, accuracy: 1e-9)
                let joints = try XCTUnwrap(sample["jointPositions"] as? [String: Double])
                // Joints that stand still during the sweep are left out.
                guard Set(positions).count > 1 else { continue }
                XCTAssertEqual(joints["slide"], position, "Each sample must name the position it was checked at")
                XCTAssertEqual(try XCTUnwrap(joints["follow"]), position / 10, accuracy: 1e-12)
            }
            return (positions, try XCTUnwrap(report["unreachablePositions"] as? [Double]),
                    try XCTUnwrap((report["pairs"] as? [[String: Any]])?.first?["minimumAt"] as? Double))
        }
        for (from, to) in [(-0.4, 0.8), (0.8, -0.4)] {
            let swept = try await sweep(from, to, steps: 73)
            XCTAssertEqual(swept.unreachable, [])
            XCTAssertEqual(swept.positions.count, 73)
            XCTAssertEqual(swept.positions.first, from)
            XCTAssertEqual(swept.positions.last, to)
            XCTAssertEqual(swept.minimumAt, 0.8)
        }
        let still = try await sweep(0.8, 0.8, steps: 2)
        XCTAssertEqual(still.positions, [0.8, 0.8])
        XCTAssertEqual(still.unreachable, [])
        // A position past the limit is not one that rounding put there.
        let past = try await sweep(0.8, 0.80001, steps: 2)
        XCTAssertEqual(past.positions, [0.8])
        XCTAssertEqual(past.unreachable, [0.80001])
        // A range that rounding put just past the limit was checked at the limit.
        let rounded = try await sweep(0, (0.8).nextUp, steps: 2)
        XCTAssertEqual(rounded.positions, [0, 0.8])
        // So does a joint moved for a render, with what follows it.
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        for (position, reached) in [(0.8, 0.8), ((0.8).nextUp, 0.8), ((-0.4).nextDown, -0.4)] {
            let render = try content(try await tools.handle(name: "lad_render", arguments: [
                "jointPositions": ["slide": position], "width": 320, "height": 256]))
            XCTAssertEqual((render["jointPositions"] as? [String: Double])?["slide"], reached)
        }
        do {
            _ = try await tools.handle(name: "lad_render", arguments: ["jointPositions": ["slide": 0.80001], "width": 320, "height": 256])
            XCTFail("The joint is limited to 0.8")
        } catch { XCTAssertTrue(error.localizedDescription.contains("motion limits"), error.localizedDescription) }
    }

    private func assertVector(_ actual: [Double], _ expected: [Double], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (a, b) in zip(actual, expected) { XCTAssertEqual(a, b, accuracy: 1e-6, file: file, line: line) }
    }

    private func content(_ result: CADAgentToolResult) throws -> [String: Any] {
        result.metadata
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-agent-motion-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func mesh() throws -> PreviewMesh {
        let parts = [PartNode(id: "base", name: "Base", solidIndices: [0]), PartNode(id: "arm", name: "Arm", solidIndices: [1])]
        let motion = AssemblyMotion(grounded: ["base"], connectors: [
            .init(id: "base-pin", part: "base", origin: [0, 0, 0]),
            .init(id: "arm-pin", part: "arm", origin: [0, 0, 0])],
            joints: [.init(id: "hinge", type: .revolute, parent: "base-pin", child: "arm-pin", limits: [-180, 180])])
        let base: [[Double]] = [[-1,-1,-1],[1,-1,-1],[1,1,-1],[-1,1,-1],[-1,-1,1],[1,-1,1],[1,1,1],[-1,1,1]]
        let arm: [[Double]] = [[3,-0.5,-0.5],[9,-0.5,-0.5],[9,0.5,-0.5],[3,0.5,-0.5],[3,-0.5,0.5],[9,-0.5,0.5],[9,0.5,0.5],[3,0.5,0.5]]
        let triangles = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        var preview = PreviewMesh(vertices: base + arm, triangles: triangles + triangles.map { $0.map { $0 + 8 } },
            edges: [], bounds: [-1,-1,-1,9,1,1], volume: 14, area: 50, solids: 2, faces: 12,
            buildSeconds: 0, threads: 1, stepPath: "/session/assembly-motion", triangleSolids: Array(repeating: 0, count: 12) + Array(repeating: 1, count: 12), parts: parts)
        preview.assemblyMotion = motion
        preview.assemblyPose = try motion.solve(parts: parts)
        return preview
    }
}
