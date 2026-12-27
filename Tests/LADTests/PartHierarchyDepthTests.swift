import CryptoKit
import XCTest
@testable import LAD

/// A design from someone else can nest its parts arbitrarily. Every reader of
/// parts must refuse too deep a nesting before it exhausts the stack of a
/// background thread, which is a sixteenth of the main thread's.
final class PartHierarchyDepthTests: XCTestCase {
    private static let refusal = "Invalid LAD design. The parts hierarchy is nested too deeply."

    /// Parts JSON with one solid below `depth` folders. A malformed innermost
    /// part makes the decoder build its error at the deepest point.
    private func nestedParts(depth: Int, malformed: Bool = false) -> String {
        var parts = malformed ? #"{"id":"body","name":7,"solidIndices":[0]}"# : #"{"id":"body","name":"Body","solidIndices":[0]}"#
        for level in 0..<depth { parts = #"{"id":"folder-\#(level)","name":"Folder","solidIndices":[],"children":[\#(parts)]}"# }
        return "[\(parts)]"
    }

    private final class Box<Value>: @unchecked Sendable { var value: Value? }

    /// Runs on a stack of the size that Swift's concurrency threads have.
    private func onSmallStack<T: Sendable>(_ body: @escaping @Sendable () throws -> T) -> Result<T, Error> {
        let box = Box<Result<T, Error>>(), finished = expectation(description: "Finished")
        let thread = Thread { box.value = Result(catching: body); finished.fulfill() }
        thread.stackSize = 512 * 1_024
        thread.start()
        wait(for: [finished], timeout: 30)
        return box.value!
    }

    private func assertDepthHolds<T: Sendable>(file: StaticString = #filePath, line: UInt = #line,
                                              _ read: @escaping @Sendable (_ parts: String) throws -> T) throws -> T {
        for malformed in [true, false] {
            for depth in [33, 60, 120, 200, 240] {
                let parts = nestedParts(depth: depth, malformed: malformed)
                XCTAssertThrowsError(try onSmallStack { try read(parts) }.get(), "\(depth)", file: file, line: line) {
                    XCTAssertEqual($0.localizedDescription, Self.refusal, file: file, line: line)
                }
            }
        }
        let deepest = nestedParts(depth: PartNode.maximumDepth)
        return try onSmallStack { try read(deepest) }.get()
    }

    func testPartsAndLayoutsRefuseDeepNestingWhileDecoding() throws {
        let nodes = try assertDepthHolds { try JSONDecoder().decode([PartNode].self, from: Data($0.utf8)) }
        XCTAssertEqual(nodes.flatMap(\.flattened).count, 33)
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(nodes, solidCount: 1))
        XCTAssertEqual(try JSONDecoder().decode([PartNode].self, from: JSONEncoder().encode(nodes)), nodes)
        let layout = try assertDepthHolds {
            try JSONDecoder().decode(PartLayout.self, from: Data(
                #"{"nodes":\#($0),"movedNodeIDs":[],"userFolderIDs":[],"renamedNodes":{},"collapsedNodeIDs":[]}"#.utf8))
        }
        XCTAssertEqual(layout.nodes, nodes)
    }

    func testPartsKeepTheirFieldsAndEmptyFolders() throws {
        let nodes = try JSONDecoder().decode([PartNode].self, from: Data(#"""
        [{"id":"a","name":"A","solidIndices":[0],"children":null,"color":{"red":1,"green":0.5,"blue":0}},
         {"id":"b","name":"B","solidIndices":[],"children":[]},
         {"id":"c","name":"C","solidIndices":[1],"children":[{"id":"d","name":"D","solidIndices":[2]},{"id":"e","name":"E","solidIndices":[3]}]}]
        """#.utf8))
        XCTAssertEqual(nodes, [
            PartNode(id: "a", name: "A", solidIndices: [0], color: PartColor(red: 1, green: 0.5, blue: 0)),
            PartNode(id: "b", name: "B", solidIndices: [], children: []),
            PartNode(id: "c", name: "C", solidIndices: [1], children: [PartNode(id: "d", name: "D", solidIndices: [2]),
                                                                       PartNode(id: "e", name: "E", solidIndices: [3])])])
        XCTAssertThrowsError(try JSONDecoder().decode([PartNode].self, from: Data(#"[{"id":"a","name":"A","solidIndices":[],"children":7}]"#.utf8)))
    }

    /// A build result written by a design's program.
    func testBuildResultRefusesDeepNesting() throws {
        let folder = try EngineArtifact.canonicalDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("LAD-nested-result-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var mesh = PreviewMesh(vertices: [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1]],
                               triangles: [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]], edges: [[0, 0, 0, 1, 0, 0]],
                               bounds: [0, 0, 0, 1, 1, 1], volume: 1.0 / 6, area: 2.366, solids: 1, faces: 4, buildSeconds: 0.25,
                               threads: 8, stepPath: "/private/tmp/model.step", triangleSolids: [0, 0, 0, 0],
                               edgeSolids: [0], parts: [PartNode(id: "marker", name: "Part", solidIndices: [0])])
        mesh.vertexNormals = [0, 0, 1, 1, 0, 0, 0, 1, 0, 0, 0, 1]
        let url = try mesh.writeWorkerResult(to: folder)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let marker = String(decoding: try JSONSerialization.data(withJSONObject: XCTUnwrap(result["parts"]), options: .sortedKeys), as: UTF8.self)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self)
        XCTAssertTrue(text.contains(marker))
        let read = try assertDepthHolds { parts in
            try Data(text.replacingOccurrences(of: marker, with: parts).utf8).write(to: url)
            return try EngineService.decodePreview(url, in: folder)
        }
        XCTAssertEqual(read.parts?.flatMap(\.flattened).count, 33)
    }

    /// A design package someone else made, with every hash in order.
    func testDesignRefusesDeepNesting() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-nested-\(UUID()).lad", isDirectory: true)
        addTeardownBlock { ProjectPackage.discardSession(at: url); try? FileManager.default.removeItem(at: url) }
        let revision = ProjectRevision(model: .bracket, parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        try ProjectPackage.write(LADProject(messages: [], revisions: [revision], selectedRevisionID: revision.id, projectID: UUID()), to: url)
        let rootURL = url.appendingPathComponent("project.json"), original = try Data(contentsOf: rootURL)
        let read = try assertDepthHolds { parts in
            ProjectPackage.discardSession(at: url)
            func object(_ data: Data) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]) }
            /// Stores a record under its hash, as a save does.
            func store(_ data: Data, replacing reference: Any?) throws -> [String: Any] {
                let old = try XCTUnwrap((reference as? [String: Any])?["path"] as? String), hash = SHA256.hexDigest(data)
                let oldHash = try XCTUnwrap((reference as? [String: Any])?["sha256"] as? String)
                let path = old.replacingOccurrences(of: oldHash, with: hash)
                try data.write(to: url.appendingPathComponent(path))
                return ["path": path, "sha256": hash]
            }
            var root = try object(original)
            var index = try object(Data(contentsOf: url.appendingPathComponent(try XCTUnwrap((root["revisions"] as? [String: Any])?["path"] as? String))))
            var entries = try XCTUnwrap(index["entries"] as? [[String: Any]])
            entries[0]["parts"] = try store(Data(#"{"parts":\#(parts)}"#.utf8), replacing: entries[0]["parts"])
            index["entries"] = entries
            root["revisions"] = try store(JSONSerialization.data(withJSONObject: index), replacing: root["revisions"])
            try JSONSerialization.data(withJSONObject: root).write(to: rootURL)
            return try ProjectPackage.read(from: url)
        }
        XCTAssertEqual(read.revisions.first?.parts?.flatMap(\.flattened).count, 33)
    }
}
