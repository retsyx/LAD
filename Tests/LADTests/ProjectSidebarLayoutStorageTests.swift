import Foundation
import XCTest
@testable import LAD

final class ProjectSidebarLayoutStorageTests: XCTestCase {
    func testNewAndUnspecifiedProjectsUseIndependentThreeQuarterPartsPreference() throws {
        let empty = LADProject(messages: [], revisions: [], selectedRevisionID: nil)
        XCTAssertEqual(empty.partsPaneFraction, 0.75)
        var other = empty
        other.partsPaneFraction = 0.4
        XCTAssertEqual(empty.partsPaneFraction, 0.75)
        XCTAssertEqual(LADProject(messages: [], revisions: [], selectedRevisionID: nil).partsPaneFraction, 0.75)
        var records = try SavedProject(empty).records()
        XCTAssertEqual(records["partsPaneFraction"] as? Double, 0.75)
        records.removeValue(forKey: "partsPaneFraction")
        let restored = try SavedProject(records: records).read()
        XCTAssertEqual(restored.partsPaneFraction, 0.75)
        XCTAssertTrue(restored.revisions.isEmpty)
        XCTAssertTrue(restored.messages.isEmpty)
        records["partsPaneFraction"] = NSNull()
        XCTAssertEqual(try SavedProject(records: records).read().partsPaneFraction, 0.75)
    }

    func testSavedDesignAndSaveNewRetainPreferredPartsFractionWithoutChangingHistory() throws {
        var original = project()
        original.partsPaneFraction = 0.62
        let saved = try SavedProject(original)
        XCTAssertEqual(try saved.records()["partsPaneFraction"] as? Double, 0.62)
        let fullCopy = try saved.read()
        XCTAssertEqual(fullCopy.partsPaneFraction, 0.62)
        XCTAssertEqual(fullCopy.revisions.map(\.id), original.revisions.map(\.id))
        XCTAssertEqual(fullCopy.selectedRevisionID, original.selectedRevisionID)
        let newCopy = try SaveNewProject.snapshot(from: original)
        let savedNew = try SavedProject(newCopy).read()
        XCTAssertEqual(savedNew.partsPaneFraction, 0.62)
        XCTAssertEqual(savedNew.revisions.map(\.id), [original.revisions.last!.id])
        XCTAssertNotEqual(savedNew.projectID, original.projectID)
        XCTAssertEqual(original.revisions.count, 2)
    }

    func testSeparateSavedFilesAndCopiesKeepTheirOwnSidebarFraction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-sidebar-layout-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var first = project(), second = project()
        first.partsPaneFraction = 0.35
        second.partsPaneFraction = 0.85
        let firstURL = directory.appendingPathComponent("First.lad")
        let secondURL = directory.appendingPathComponent("Second.lad")
        let copyURL = directory.appendingPathComponent("Copy.lad")
        try ProjectStore.write(first, to: firstURL)
        try ProjectStore.write(second, to: secondURL)
        try ProjectStore.write(ProjectStore.read(from: firstURL), to: copyURL)
        XCTAssertEqual(try ProjectStore.read(from: firstURL).partsPaneFraction, 0.35)
        XCTAssertEqual(try ProjectStore.read(from: secondURL).partsPaneFraction, 0.85)
        XCTAssertEqual(try ProjectStore.read(from: copyURL).partsPaneFraction, 0.35)
    }

    func testInvalidSidebarFractionsAreRejectedBeforeSavingAndWhenReadingArchives() throws {
        for fraction in [Double.nan, .infinity, -.infinity, -0.01, 1.01] {
            var value = project()
            value.partsPaneFraction = fraction
            XCTAssertThrowsError(try SavedProject(value))
        }
        let records = try SavedProject(project()).records()
        let invalidValues: [Any] = [-0.01, 1.01, "0.75", true, [0.75], ["fraction": 0.75]]
        for invalid in invalidValues {
            var changed = records
            changed["partsPaneFraction"] = invalid
            try assertRefused(changed)
        }
        for fraction in [0.0, 0.1, 0.75, 0.9, 1.0] {
            var value = project()
            value.partsPaneFraction = fraction
            XCTAssertEqual(try SavedProject(value).read().partsPaneFraction, fraction)
        }
    }

    private func project() -> LADProject {
        let revisions = [ProjectRevision(model: .bracket), ProjectRevision(model: .bracket)]
        return LADProject(messages: [], revisions: revisions, selectedRevisionID: revisions[0].id, projectID: UUID())
    }
}
