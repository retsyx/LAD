import Foundation
import XCTest
@testable import LAD

/// The user reads a design version's title and summary, so an external agent's
/// commit has real ones: its own, or those of the design it changed.
@MainActor
final class ExternalAgentDescriptionTests: XCTestCase {
    private let bracket = ModelSpec(title: "Wall bracket", summary: "Holds a shelf of 200 mm.", units: "mm", script: "result = cq.Solid.makeBox(1, 1, 1)\n")

    func testABuildIsDescribedLikeTheDesignItIsBasedOn() async throws {
        let old = ProjectRevision(model: ModelSpec(title: "First bracket", summary: "Holds a shelf of 100 mm.", units: "mm", script: bracket.script))
        let session = try session(current: bracket, versions: [old])
        defer { session.cancel() }
        let uploaded = try await session.uploadFile(data: Data(bracket.script.utf8), name: "bracket.py")
        let program = try XCTUnwrap(uploaded["fileID"] as? String)
        let long = String(repeating: "a", count: 161)
        // What lad_build and lad_commit are given, and what the user reads.
        let table: [(build: [String: Any], title: String?, summary: String?, expected: [String])] = [
            ([:], nil, nil, [bracket.title, bracket.summary]),
            (["title": "Corner bracket"], nil, nil, ["Corner bracket", bracket.summary]),
            (["summary": "Holds two shelves."], nil, nil, [bracket.title, "Holds two shelves."]),
            (["title": "Corner bracket", "summary": "Holds two shelves."], "Bracket", "Holds one shelf.", ["Bracket", "Holds one shelf."]),
            ([:], nil, "Holds one shelf.", [bracket.title, "Holds one shelf."]),
        ]
        for (arguments, title, summary, expected) in table {
            let artifactID = try await build(arguments.merging(["programID": program]) { $1 }, in: session)
            let candidate = try await session.candidate(artifactID: artifactID, title: title, summary: summary)
            XCTAssertEqual([candidate.model.title, candidate.model.summary], expected)
            for (title, summary) in [(" ", nil), (long, nil), (nil, "\n"), (nil, String(repeating: "a", count: 6_001))] as [(String?, String?)] {
                do {
                    _ = try await session.candidate(artifactID: artifactID, title: title, summary: summary)
                    XCTFail("Not a text the design can have")
                } catch { XCTAssertTrue(error.localizedDescription.contains("nonempty text of at most"), error.localizedDescription) }
            }
        }
        let current = try await session.candidate(artifactID: "current")
        XCTAssertEqual(current.model, bracket)
    }

    func testANewDesignIsCommittedOnlyWithATitleAndASummary() async throws {
        guard ProcessInfo.processInfo.environment["LAD_RUN_ENGINE_TESTS"] == "1" else {
            throw XCTSkip("Set LAD_RUN_ENGINE_TESTS=1 to build an external agent's new design.")
        }
        let session = try session(current: nil)
        defer { session.cancel() }
        let uploaded = try await session.uploadFile(data: Data(bracket.script.utf8), name: "box.py")
        let program = try XCTUnwrap(uploaded["fileID"] as? String)
        for (given, missing) in [([:], ["title", "summary"]), (["title": "Box"], ["summary"]), (["summary": "A box of 1 mm."], ["title"])] as [([String: Any], [String])] {
            let artifactID = try await build(given.merging(["programID": program]) { $1 }, in: session)
            do {
                _ = try await session.candidate(artifactID: artifactID)
                XCTFail("The user would read a placeholder")
            } catch {
                XCTAssertEqual(error.localizedDescription, "The user reads the design's title and summary, and this build has no \(missing.joined(separator: " or ")). "
                               + "Repeat the commit with \(missing.joined(separator: " and ")).")
            }
            let candidate = try await session.candidate(artifactID: artifactID, title: missing.contains("title") ? "Box" : nil,
                                                        summary: missing.contains("summary") ? "A box of 1 mm." : nil)
            XCTAssertEqual([candidate.model.title, candidate.model.summary], ["Box", "A box of 1 mm."])
        }
    }

    private func build(_ arguments: [String: Any], in session: ProjectAgentSession) async throws -> String {
        let built = try await session.call(name: "lad_build", arguments: arguments).result
        return try XCTUnwrap(built.metadata["artifactID"] as? String)
    }

    /// The current design's build is a file of its own, so that building its program again takes no engine.
    private func session(current: ModelSpec?, versions: [ProjectRevision] = []) throws -> ProjectAgentSession {
        var preview: PreviewMesh?
        if current != nil {
            let native = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-described-\(UUID().uuidString).brep")
            try Data("DBRep_DrawableShape\n".utf8).write(to: native)
            addTeardownBlock { try? FileManager.default.removeItem(at: native) }
            preview = BoxPreview.make([[0, 0, 0, 1, 1, 1]], path: native.deletingPathExtension().path)
            preview?.brepPath = native.path
        }
        return try ProjectAgentSession(python: current == nil ? EngineService.defaultPython : "/missing/python", threads: 2, current: current,
            currentPreview: preview, versions: ProjectVersionContext(revisions: versions, selectedRevisionID: nil, projectName: nil))
    }
}
