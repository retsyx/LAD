import Foundation
import XCTest
@testable import LAD

final class PartColorStorageTests: XCTestCase {
    func testRoundtripRetainsRevisionColorsAndProjectRecentColorsWithoutDisplayData() throws {
        var original = project()
        original.revisions[0].partColors = ["case": PartColor.curated[0], "lid": PartColor.curated[3]]
        original.revisions[1].partColors = ["case": PartColor.curated[7], "lid": PartColor.curated[12]]
        original.recentPartColors = [PartColor.curated[12], PartColor.curated[7], PartColor.curated[0]]
        let saved = try SavedProject(original)

        let restored = try saved.read()
        XCTAssertEqual(restored.revisions.map(\.partColors), original.revisions.map(\.partColors))
        XCTAssertEqual(restored.recentPartColors, original.recentPartColors)
        XCTAssertEqual(restored.revisions.map(\.partLayout), original.revisions.map(\.partLayout))
        XCTAssertEqual(restored.selectedRevisionID, original.selectedRevisionID)
        XCTAssertEqual(restored.messages, original.messages)
        XCTAssertEqual(restored.showGrid, false)
        XCTAssertTrue(restored.revisions.allSatisfy { $0.preview == nil })

        let records = try saved.records()
        XCTAssertEqual((records["recentPartColors"] as? [[String: Any]])?.count, 3)
        let revisions = try XCTUnwrap(records["revisions"] as? [[String: Any]])
        XCTAssertTrue(revisions.allSatisfy { ($0["partColors"] as? [String: Any])?.count == 2 })
        XCTAssertTrue(revisions.allSatisfy { $0["preview"] == nil && $0["stepData"] == nil })
        let assets = try XCTUnwrap(records["assets"] as? [String: Data])
        var uncolored = original
        for index in uncolored.revisions.indices { uncolored.revisions[index].partColors = nil }
        uncolored.recentPartColors = nil
        let uncoloredRecords = try SavedProject(uncolored).records()
        let uncoloredAssets = try XCTUnwrap(uncoloredRecords["assets"] as? [String: Data])
        XCTAssertEqual(assets.count, 1, "Both revisions share the same CAD program asset")
        XCTAssertEqual(assets, uncoloredAssets, "Colors are document metadata and must not add file assets")
    }

    func testOpacityRoundTripsAndOpaqueColorsKeepTheirThreeComponentEncoding() throws {
        let opaque = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PartColor.curated[0])) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(opaque).keys), ["red", "green", "blue"])
        let translucent = PartColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 0.25)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(translucent)) as? [String: Double]
        XCTAssertEqual(encoded, ["red": 0.2, "green": 0.4, "blue": 0.6, "alpha": 0.25])
        XCTAssertEqual(try JSONDecoder().decode(PartColor.self, from: Data(#"{"red":0.2,"green":0.4,"blue":0.6}"#.utf8)).alpha, 1)

        var value = project()
        value.revisions[0].partColors = ["case": translucent, "lid": PartColor(red: 1, green: 0, blue: 0, alpha: 0)]
        let restored = try SavedProject(value).read()
        XCTAssertEqual(restored.revisions[0].partColors, value.revisions[0].partColors)
        for alpha in [-0.01, 1.01, Double.nan, Double.infinity] {
            var invalid = project()
            invalid.revisions[0].partColors = ["case": PartColor(red: 0.2, green: 0.4, blue: 0.6, alpha: alpha)]
            XCTAssertThrowsError(try SavedProject(invalid), "Alpha \(alpha) must not be saved")
        }
    }

    func testColorsMustReferToExistingNodesWithTheirOwnGeometry() throws {
        let invalidIDs = ["missing-part", "custom-folder"]
        for id in invalidIDs {
            var value = project()
            value.revisions[0].partColors = [id: PartColor.curated[0]]
            XCTAssertThrowsError(try SavedProject(value), "Color for \(id) must not be saved")
        }
        var value = project()
        // The Case assembly itself owns solid 0 and must be colorable even
        // though the Lid is nested below it.
        value.revisions[0].partColors = ["case": PartColor.curated[1]]
        XCTAssertNoThrow(try SavedProject(value))
    }

    func testInvalidComponentsAndRecentListsCannotBeSaved() throws {
        let invalid = [
            PartColor(red: -.infinity, green: 0.5, blue: 0.5),
            PartColor(red: 0.5, green: .nan, blue: 0.5),
            PartColor(red: -0.01, green: 0.5, blue: 0.5),
            PartColor(red: 0.5, green: 0.5, blue: 1.01)
        ]
        for color in invalid {
            var value = project()
            value.revisions[0].partColors = ["lid": color]
            XCTAssertThrowsError(try SavedProject(value))
            value.revisions[0].partColors = nil
            value.recentPartColors = [color]
            XCTAssertThrowsError(try SavedProject(value))
        }
        var value = project()
        value.recentPartColors = [PartColor.curated[0], PartColor.curated[0]]
        XCTAssertThrowsError(try SavedProject(value))
        value.recentPartColors = Array(PartColor.curated.prefix(PartColor.maximumRecentCount + 1))
        XCTAssertThrowsError(try SavedProject(value))
    }

    func testReaderRejectsCorruptColorMetadata() throws {
        var value = project()
        value.revisions[0].partColors = ["lid": PartColor.curated[0]]
        let validRecords = try SavedProject(value).records()
        for (id, color) in [("missing", ["red": 0.3, "green": 0.4, "blue": 0.5]),
                            ("lid", ["red": 2.0, "green": 0.4, "blue": 0.5])] {
            var changed = validRecords
            var revisions = try XCTUnwrap(changed["revisions"] as? [[String: Any]])
            revisions[0]["partColors"] = [id: color]
            changed["revisions"] = revisions
            try assertRefused(changed)
        }
        var changed = validRecords
        changed["recentPartColors"] = [["red": 0.3, "green": 0.4, "blue": 0.5],
                                       ["red": 0.3, "green": 0.4, "blue": 0.5]]
        try assertRefused(changed)
    }

    func testProjectsWithoutColorMetadataRemainUncoloredAndDoNotInheritRecents() throws {
        let untouched = project()
        let records = try SavedProject(untouched).records()
        XCTAssertNil(records["recentPartColors"])
        XCTAssertTrue((records["revisions"] as? [[String: Any]])?.allSatisfy { $0["partColors"] == nil } == true)
        var colored = project()
        colored.recentPartColors = [PartColor.curated[4]]
        colored.revisions[1].partColors = ["lid": PartColor.curated[4]]
        XCTAssertEqual(try SavedProject(colored).read().recentPartColors, colored.recentPartColors)
        let restored = try SavedProject(untouched).read()
        XCTAssertNil(restored.recentPartColors)
        XCTAssertTrue(restored.revisions.allSatisfy { $0.partColors == nil })
    }

    private func project() -> LADProject {
        let assembly = PartNode(id: "case", name: "Case", solidIndices: [0], children: [
            PartNode(id: "lid", name: "Lid", solidIndices: [1])
        ])
        let custom = PartNode(id: "custom-folder", name: "My assembly", solidIndices: [], children: [assembly])
        let layout = PartLayout(nodes: [custom], movedNodeIDs: ["case"], userFolderIDs: ["custom-folder"],
                                collapsedNodeIDs: ["custom-folder"])
        let first = ProjectRevision(model: .bracket, partLayout: layout, parts: [assembly])
        let last = ProjectRevision(model: .bracket, partLayout: layout, parts: [assembly])
        return LADProject(messages: [ChatMessage(role: "user", content: "Create a case")],
                          revisions: [first, last], selectedRevisionID: last.id, projectID: UUID(), showGrid: false)
    }
}
