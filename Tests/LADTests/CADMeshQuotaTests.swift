import Foundation
import XCTest
@testable import LAD

/// A reconstruction keeps within its limits however long it works, and can
/// always be finished.
final class CADMeshQuotaTests: XCTestCase {
    func testAnItemMakesRoomFromTheLeastNeededAndOldestAndNeverFromRequiredOnes() {
        var quota = CADMeshQuota(limit: 100)
        let needs: [String: CADMeshQuota.Need] = ["revision": .required, "cited": .cited]
        func add(_ id: String, _ bytes: Int, leaving room: Int = 0) -> [String]? {
            quota.add(id, bytes: bytes, leaving: room) { needs[$0] ?? .none }
        }
        XCTAssertEqual(add("revision", 30), [])
        XCTAssertEqual(add("cited", 20), [])
        XCTAssertEqual(add("a", 20), [])
        XCTAssertEqual(add("b", 20), [])
        XCTAssertEqual(add("a", 20), [], "An item kept already counts once and as used now")
        XCTAssertEqual(quota.bytes, 90)
        XCTAssertEqual(add("c", 20), ["b"])
        XCTAssertNil(add("d", 71), "Required items stay")
        XCTAssertNil(add("d", 61, leaving: 10))
        XCTAssertEqual(quota.bytes, 90, "What does not fit releases nothing")
        XCTAssertEqual(add("d", 60, leaving: 10), ["a", "c", "cited"], "Cited items go last")
        XCTAssertEqual(quota.bytes, 90)
        quota.remove("d")
        quota.remove("d")
        XCTAssertEqual(quota.bytes, 30)
    }

    func testAnyOrderOfUsesCountsExactlyWhatIsKept() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var quota = CADMeshQuota(limit: 1000), kept: [String: Int] = [:]
            let required = Set((0..<4).map(String.init))
            for _ in 0..<300 {
                let id = String(Int.random(in: 0..<40, using: &random)), size = kept[id] ?? Int.random(in: 1...400, using: &random)
                let fixed = kept.filter { required.contains($0.key) }.values.reduce(0, +)
                switch Int.random(in: 0..<8, using: &random) {
                case 0: quota.remove(id); kept[id] = nil
                case 1: quota.use(id)
                default:
                    if let released = quota.add(id, bytes: size, need: { required.contains($0) ? .required : .none }) {
                        XCTAssertTrue(required.isDisjoint(with: released) && !released.contains(id))
                        released.forEach { kept[$0] = nil }
                        kept[id] = size
                    } else { XCTAssertGreaterThan(fixed + size, 1000) }
                }
                XCTAssertEqual(quota.bytes, kept.values.reduce(0, +))
                XCTAssertLessThanOrEqual(quota.bytes, 1000)
                XCTAssertTrue((0..<40).allSatisfy { quota.contains(String($0)) == (kept[String($0)] != nil) })
            }
        }
    }

    @MainActor
    func testInspectionsNeverUseUpTheRoomToFinish() async throws {
        let task = try Reconstruction(recordLimit: 55_000, fileLimit: 500_000)
        let start = try await task.open()
        let outline = try await task.inspect(start, ["kind": "section", "scope": "all", "planes": [1, 3].map { Reconstruction.plane($0) }])
        let extrusion = try await task.fit(start, [outline], ["extrusion"])
        let preview = try await task.edit(start, ["kind": "body", "operation": "create", "target_body": "body-main",
            "tool": ["fit_candidate": extrusion, "extent": ["mode": "bounded", "interval": [-1, 3]]]])
        let built = try await task.commit(preview, on: start)
        let top: [String: Any] = ["kind": "select", "normal": ["direction": [0, 0, 1], "angle": 0.1, "oriented": true]]
        let early = try await task.inspect(built, top)
        let plane = try await task.fit(built, [early], ["plane"])
        for height in 1...4 {
            _ = try await task.inspect(built, ["kind": "section", "scope": "all", "plane": Reconstruction.plane(Double(height) / 4)])
            try task.checkFiles()
        }

        let repeated = try await task.fit(start, [outline], ["extrusion"])
        XCTAssertEqual(repeated, extrusion, "The evidence and fits a revision was built from stay")
        for (step, call): (String, () async throws -> Void) in [
            ("fit", { _ = try await task.fit(built, [early], ["plane"]) }),
            ("inspect", { _ = try await task.inspect(built, ["kind": "grow", "seed": ["evidence_ref": early], "max_geodesic_distance": 1]) }),
            ("compare", { _ = try await task.call("lad_mesh_compare", ["targetID": built, "scope": early]) }),
            ("compare a selector", { _ = try await task.call("lad_mesh_compare", ["targetID": built, "scope": ["evidence_ref": early]]) })
        ] {
            await assertThrows("LAD released the evidence \(early) to make room", "Inspect again", step, call)
        }
        await assertThrows("LAD released the fit \(plane) to make room", "Fit the same evidence again", "edit") {
            _ = try await task.edit(built, ["kind": "construction", "operation": "add", "construction_id": "top", "tool": ["fit_candidate": plane]])
        }
        let again = try await task.inspect(built, top)
        XCTAssertEqual(again, early)
        let refitted = try await task.fit(built, [early], ["plane"])
        XCTAssertEqual(refitted, plane)
        _ = try await task.edit(built, ["kind": "construction", "operation": "add", "construction_id": "top", "tool": ["fit_candidate": plane]])

        let report = try await task.call("lad_mesh_compare", ["targetID": built, "quality": "final"])
        XCTAssertEqual((report["payload"] as? [String: Any])?["acceptance"] as? String, "pass")
        for height in 6...7 {
            _ = try await task.inspect(built, ["kind": "section", "scope": "all", "plane": Reconstruction.plane(Double(height) / 5)])
        }
        try task.checkFiles()
        let program = try XCTUnwrap(task.session.program(contextID: task.context, revisionID: built))
        XCTAssertNil(try task.session.validateFinalDelivery(program: program))
        let exported = try await task.call("lad_mesh_export_step", ["revisionID": built, "comparisonID": XCTUnwrap(report["comparisonID"])])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(exported["path"] as? String)))
        let undone = try await task.call("lad_mesh_undo", ["expectedRevisionID": built])
        XCTAssertEqual(undone["revisionID"] as? String, start)
        let redone = try await task.call("lad_mesh_redo", ["expectedRevisionID": start])
        XCTAssertEqual(redone["revisionID"] as? String, built)
    }

    @MainActor
    func testBodiesOfAbandonedPreviewsMakeRoomForLaterEdits() async throws {
        // A box takes just under 3,000 bytes, so two fit.
        let task = try Reconstruction(nativeLimit: 6_500)
        let start = try await task.open()
        func box(_ height: Double) -> [String: Any] {
            ["kind": "body", "operation": "create", "target_body": "body-main", "tool": ["family": "box", "geometry": ["size": [12, 8, height]]]]
        }
        let abandoned = try await task.edit(start, box(1))
        _ = try await task.edit(start, box(2))
        let complete = try await task.edit(start, box(4))
        await assertThrows("LAD released the preview \(abandoned) to make room", "Stage its edit again", "compare") {
            _ = try await task.call("lad_mesh_compare", ["targetID": abandoned])
        }
        await assertThrows("LAD released the preview \(abandoned) to make room", "Stage its edit again", "commit") {
            _ = try await task.commit(abandoned, on: start)
        }
        let built = try await task.commit(complete, on: start)
        let other = try await task.edit(start, box(5))
        _ = try await task.call("lad_mesh_branch", ["revisionID": start])
        _ = try await task.commit(other, on: start)
        for _ in 0..<2 {
            await assertThrows("more than the committed revisions leave", "deliver a committed revision", "edit") { _ = try await task.edit(start, box(6)) }
        }
        let report = try await task.call("lad_mesh_compare", ["targetID": built, "quality": "final"])
        XCTAssertEqual((report["payload"] as? [String: Any])?["acceptance"] as? String, "pass", "A body that did not fit leaves the committed ones")
    }

    /// Separate engines let calls overlap: one engine runs one at a time.
    @MainActor
    func testARunningCallKeepsWhatItWorksOnUntilItEnds() async throws {
        let task = try Reconstruction(recordLimit: 45_000, fileLimit: 500_000)
        let start = try await task.open()
        let evidence = try await task.inspect(start, ["kind": "select", "normal": ["direction": [0, 0, 1], "angle": 0.1, "oriented": true]])
        let plane = try await task.fit(start, [evidence], ["plane"])
        let datum: [String: Any] = ["kind": "construction", "operation": "add", "construction_id": "top", "tool": ["fit_candidate": plane]]
        // The step names the fit, and its program outlasts everything here.
        let arguments = try task.stage(["kind": "body", "operation": "program_replace", "body_ids": [plane]],
                                       program: "import time\ntime.sleep(300)\nresult = cq.Solid.makeBox(1, 1, 1)\n")
        var ended = false
        let running = Task {
            defer { ended = true }
            _ = try await task.call("lad_mesh_try_edit", ["revisionID": start].merging(arguments) { $1 }, engine: EngineService())
        }
        for height in 1...5 {
            _ = try await task.inspect(start, ["kind": "section", "scope": "all", "plane": Reconstruction.plane(Double(height) / 4)])
        }
        XCTAssertFalse(ended)
        _ = try await task.edit(start, datum)
        running.cancel()
        do { try await running.value; XCTFail("The step was canceled") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        for height in 6...10 {
            _ = try await task.inspect(start, ["kind": "section", "scope": "all", "plane": Reconstruction.plane(Double(height) / 5)])
        }
        await assertThrows("LAD released the fit \(plane) to make room", "Fit the same evidence again", "edit") { _ = try await task.edit(start, datum) }
        try task.checkFiles()
    }

    @MainActor
    func testCanceledAndRefusedCallsTakeNoLastingRoom() async throws {
        let task = try Reconstruction(fileLimit: 300_000)
        let start = try await task.open()
        let whole: [String: Any] = ["kind": "section", "scope": "all", "planes": (1...30).map { Reconstruction.plane(Double($0) / 8) }]
        for _ in 0..<2 {
            await assertThrows("more than the open meshes leave", "Ask for less in one step", "inspect") { _ = try await task.inspect(start, whole) }
        }
        try task.checkFiles()
        for delay in [0, 1_000, 2_500] {
            let query: [String: Any] = ["kind": "section", "scope": "all", "plane": Reconstruction.plane(Double(delay + 1) / 300)]
            let canceled = Task { try await task.inspect(start, query) }
            try await Task.sleep(for: .milliseconds(delay))
            canceled.cancel()
            _ = try? await canceled.value
            _ = try await task.inspect(start, query)
        }
        try task.checkFiles()
    }

    @MainActor
    func testReopeningAMeshSharesItsGeometryAndAnotherLeavesRoomToFinish() async throws {
        let task = try Reconstruction(fileLimit: 3_000_000, size: 58)
        let start = try await task.open()
        let context = task.context
        for deviation in [0.02, 0.03, 0.04, 0.05] { _ = try await task.open(maxDeviation: deviation) }
        XCTAssertNotEqual(task.context, context, "Another allowance is another context")
        try task.checkFiles()
        try task.write(Reconstruction.box(size: 58, height: 5), "other.json")
        _ = try await task.open("other.json")
        try task.write(Reconstruction.box(size: 58, height: 6), "third.json")
        for _ in 0..<2 {
            await assertThrows("more than the meshes already open leave", "Continue with one that is open", "open") { _ = try await task.open("third.json") }
        }
        try task.checkFiles()
        task.context = context
        let report = try await task.call("lad_mesh_compare", ["targetID": start, "quality": "final"])
        XCTAssertNotNil(report["comparisonID"])
        try task.checkFiles()
    }

    @MainActor
    private func assertThrows(_ message: String, _ advice: String, _ step: String, _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("\(step) succeeded")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(message) && error.localizedDescription.contains(advice), "\(step): \(error.localizedDescription)")
        }
    }

    /// One reconstruction of a 12 × 8 × 4 mm box.
    @MainActor
    private final class Reconstruction {
        let session: CADMeshSession
        var context = ""
        private let root: URL
        private let engine = EngineService()

        init(recordLimit: Int = CADMeshSession.maximumBytes, nativeLimit: Int = CADMeshSession.maximumBytes,
             fileLimit: Int = CADMeshSession.maximumBytes, size: Int = 12) throws {
            guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
                throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 for the native sandbox reconstruction workflow.")
            }
            root = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-reconstruction-quota-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            session = CADMeshSession(workspace: try CADAgentWorkspace(directory: root), recordLimit: recordLimit, nativeLimit: nativeLimit, fileLimit: fileLimit)
            try write(Self.box(size: size, height: 4), "source.json")
            // Few samples keep a comparison about as small as the other records, so that the limits of these tests decide between them.
            try write(["reference_interpretation": ["material": "oriented_closed_boundary", "nesting": "single_component"],
                       "compare_policy": ["preview_samples": 48]], "policy.json")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        static func plane(_ height: Double) -> [String: Any] { ["origin": [0, 0, height], "normal": [0, 0, 1]] }

        /// A box whose six faces are grids of `size` × `size` squares, each two triangles.
        static func box(size: Int, height: Double) -> [String: Any] {
            var vertices: [[Double]] = [], triangles: [[Int]] = []
            func face(_ origin: [Double], _ u: [Double], _ v: [Double]) {
                let first = vertices.count
                for i in 0...size {
                    for j in 0...size {
                        let (a, b) = (Double(i) / Double(size), Double(j) / Double(size))
                        vertices.append((0..<3).map { origin[$0] + a * u[$0] + b * v[$0] })
                    }
                }
                for i in 0..<size {
                    for j in 0..<size {
                        let a = first + i * (size + 1) + j, b = a + size + 1
                        triangles += [[a, b, b + 1], [a, b + 1, a + 1]]
                    }
                }
            }
            let x = [12.0, 0, 0], y = [0, 8.0, 0], z = [0, 0, height]
            face([0, 0, 0], y, x); face(z, x, y); face([0, 0, 0], x, z)
            face(y, z, x); face([0, 0, 0], z, y); face(x, y, z)
            return ["vertices": vertices, "triangles": triangles]
        }

        func write(_ value: Any, _ path: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(path))
        }

        func call(_ name: String, _ arguments: [String: Any], engine: EngineService? = nil) async throws -> [String: Any] {
            let values = try await session.handle(name: name, arguments: arguments.merging(["contextID": context]) { $1 },
                engine: engine ?? self.engine, python: EngineService.defaultPython, threads: 2).values
            guard values["status"] as? String != "error" else { throw LADError.message(String(describing: values["diagnostics"])) }
            return values
        }

        func open(_ path: String = "source.json", maxDeviation: Double = 0.01) async throws -> String {
            let values = try await session.handle(name: "lad_mesh_open_reference",
                arguments: ["path": path, "units": "mm", "maxDeviation": maxDeviation, "policyPath": "policy.json"],
                engine: engine, python: EngineService.defaultPython, threads: 2).values
            context = try XCTUnwrap(values["contextID"] as? String, "\(values)")
            return try XCTUnwrap(values["revisionID"] as? String)
        }

        func inspect(_ revision: String, _ query: [String: Any]) async throws -> String {
            let path = "query-\(UUID().uuidString).json"
            try write(query, path)
            let values = try await call("lad_mesh_inspect", ["revisionID": revision, "queryPath": path])
            return try XCTUnwrap(values["evidenceID"] as? String)
        }

        func fit(_ revision: String, _ evidence: [String], _ families: [String]) async throws -> String {
            let values = try await call("lad_mesh_fit", ["revisionID": revision, "evidenceIDs": evidence, "families": families])
            return try XCTUnwrap((values["payload"] as? [[String: Any]])?.first?["id"] as? String, "\(values)")
        }

        func stage(_ edit: [String: Any], program: String? = nil) throws -> [String: Any] {
            let name = UUID().uuidString
            try write(edit, "edit-\(name).json")
            guard let program else { return ["editPath": "edit-\(name).json"] }
            try Data(program.utf8).write(to: root.appendingPathComponent("\(name).py"))
            return ["editPath": "edit-\(name).json", "programPath": "\(name).py"]
        }

        func edit(_ revision: String, _ edit: [String: Any]) async throws -> String {
            let values = try await call("lad_mesh_try_edit", ["revisionID": revision].merging(stage(edit)) { $1 })
            XCTAssertEqual((values["payload"] as? [String: Any])?["commit_eligible"] as? Bool, true, "\(values)")
            return try XCTUnwrap(values["previewID"] as? String)
        }

        func commit(_ preview: String, on revision: String) async throws -> String {
            let values = try await call("lad_mesh_commit", ["previewID": preview, "expectedRevisionID": revision])
            return try XCTUnwrap(values["revisionID"] as? String)
        }

        /// The files a task keeps are those it counts, within the limit.
        func checkFiles(file: StaticString = #filePath, line: UInt = #line) throws {
            var bytes = 0
            for folder in ["mesh/records", "mesh/references"] {
                for url in try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: [.fileSizeKey]) {
                    bytes += try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                }
            }
            XCTAssertEqual(session.fileQuota.bytes, bytes, file: file, line: line)
            XCTAssertLessThanOrEqual(bytes, session.fileQuota.limit, file: file, line: line)
        }
    }
}
