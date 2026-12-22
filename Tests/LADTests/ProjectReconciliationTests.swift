import Foundation
import XCTest
@testable import LAD

/// Which side of a design changed in two places is kept, and when the user has to choose.
final class ProjectReconciliationTests: XCTestCase {
    func testAnUnchangedWindowTakesTheFileAndKeepsItsOwnViewAndRequest() throws {
        let base = project()
        var file = base
        file.messages.append(ChatMessage(role: "user", content: "Asked elsewhere"))
        file.revisions.append(ProjectRevision(model: .bracket, name: "Built elsewhere"))
        file.selectedRevisionID = file.revisions[1].id
        file.showGrid = false
        file.revisions[0].hiddenSolids = [0]
        let taken = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: base, base: base))
        XCTAssertTrue(taken.loadsContents)
        XCTAssertFalse(taken.needsSave, "Nothing changed here")
        XCTAssertTrue(ProjectReconciliation.sameContents(taken.project, file))
        XCTAssertEqual(taken.project.selectedRevisionID, file.selectedRevisionID)
        XCTAssertEqual(taken.project.showGrid, false)
        XCTAssertEqual(taken.project.revisions[0].hiddenSolids, [0])

        var open = base
        open.displayMode = .translucent
        open.draftPrompt = "Not sent yet"
        open.revisions[0].jointPositions = ["hinge": 45]
        let merged = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: open, base: base))
        XCTAssertTrue(merged.loadsContents)
        XCTAssertTrue(merged.needsSave)
        XCTAssertEqual(merged.project.messages, file.messages)
        XCTAssertEqual(merged.project.displayMode, .translucent)
        XCTAssertEqual(merged.project.showGrid, false)
        XCTAssertEqual(merged.project.draftPrompt, "Not sent yet")
        XCTAssertEqual(merged.project.revisions[0].jointPositions, ["hinge": 45])
        XCTAssertEqual(merged.project.revisions[0].hiddenSolids, [0])
    }

    func testOnlyContentsChangedOnBothSidesNeedAChoice() throws {
        let base = project()
        let changes: [(String, (inout LADProject) throws -> Void)] = [
            ("message", { $0.messages.append(ChatMessage(role: "user", content: "More")) }),
            ("version", { $0.revisions.append(ProjectRevision(model: .bracket)) }),
            ("version name", { $0.revisions[0].name = "Reviewed" }),
            ("color", { $0.revisions[0].partColors = ["body": PartColor(red: 1, green: 0, blue: 0)] }),
            ("part name", { try $0.revisions[0].partLayout?.rename("body", to: "Frame") }),
            ("design name", { $0.projectName = "Renamed" }),
            ("queued request", { $0.queuedRequests = [ProjectQueuedRequest(content: "Later")] }),
            ("library", { $0.library = [ProjectLibraryItem(name: "Notes", addedBy: .user)] })
        ]
        var local = base
        local.messages.append(ChatMessage(role: "user", content: "Asked here"))
        for (name, change) in changes {
            var file = base
            try change(&file)
            XCTAssertNil(ProjectReconciliation.merge(file: file, open: local, base: base), name)
            XCTAssertEqual(ProjectReconciliation.merge(file: file, open: base, base: base)?.loadsContents, true, name)
            XCTAssertTrue(ProjectReconciliation.hasChanges(file, since: base), name)
            // The same change on both sides needs nothing.
            let same = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: file, base: base), name)
            XCTAssertFalse(same.loadsContents, name)
            XCTAssertFalse(same.needsSave, name)
        }
        var replaced = base
        replaced.projectID = UUID()
        XCTAssertNil(ProjectReconciliation.merge(file: replaced, open: base, base: base), "Another design is not a newer version")
    }

    func testViewSettingsChangedElsewhereNeverReplaceContentsChangedHere() throws {
        let base = project()
        var open = base, file = base
        open.messages.append(ChatMessage(role: "user", content: "Asked here"))
        file.projectionMode = .isometric
        try file.revisions[0].partLayout?.setExpanded(false, for: "assembly")
        let merged = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: open, base: base))
        XCTAssertFalse(merged.loadsContents)
        XCTAssertTrue(merged.needsSave)
        XCTAssertEqual(merged.project.messages, open.messages)
        XCTAssertEqual(merged.project.projectionMode, .isometric)
        XCTAssertEqual(merged.project.revisions[0].partLayout?.collapsedNodeIDs, ["assembly"])
    }

    func testLookingThroughTheHistoryElsewhereLeavesTheShownVersion() throws {
        var base = project()
        base.revisions.append(ProjectRevision(model: .bracket))
        base.selectedRevisionID = base.revisions[1].id
        var file = base
        file.selectedRevisionID = base.revisions[0].id
        let merged = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: base, base: base))
        XCTAssertFalse(merged.loadsContents)
        XCTAssertFalse(merged.needsSave)
        XCTAssertEqual(merged.project.selectedRevisionID, base.selectedRevisionID)
    }

    func testValuesLADWorksOutAgainAreNotChanges() throws {
        let base = project()
        var open = base
        open.revisions[0].validatedHash = "another"
        open.revisions[0].runtime = CADRuntime(python: "3.12", cadquery: "2", ocp: "7")
        open.revisions[0].hiddenSolids = []
        open.revisions[0].partLayout?.nodes[0].children?[0].solidIndices = [1]
        open.revisions[0].parts = nil
        open.thumbnailData = Data([1])
        XCTAssertFalse(ProjectReconciliation.hasChanges(open, since: base))
        // Expanding a folder first stores the program's own hierarchy as a layout.
        var plain = base
        plain.revisions[0].partLayout = nil
        XCTAssertTrue(ProjectReconciliation.sameContents(plain, base))
    }

    func testNoTypedTextIsLost() throws {
        func merged(_ file: String?, _ open: String?, _ base: String?) throws -> String? {
            var projects = [project(), project(), project()]
            for index in projects.indices { projects[index] = projects[0]; projects[index].draftPrompt = [file, open, base][index] }
            return try XCTUnwrap(ProjectReconciliation.merge(file: projects[0], open: projects[1], base: projects[2])).project.draftPrompt
        }
        XCTAssertEqual(try merged(nil, "Here", nil), "Here")
        XCTAssertEqual(try merged("Elsewhere", nil, nil), "Elsewhere")
        XCTAssertNil(try merged(nil, "Sent elsewhere", "Sent elsewhere"))
        XCTAssertEqual(try merged(nil, "Sent elsewhere, then more", "Sent elsewhere"), "Sent elsewhere, then more")
        XCTAssertEqual(try merged("Elsewhere", "Here", nil), "Here\n\nElsewhere")
        XCTAssertEqual(try merged("Make it", "Make it taller", "Make"), "Make it taller")
    }

    func testTasksKeepTheRecordOfTheSideThatRanThem() throws {
        var base = project()
        // A task running elsewhere shows as interrupted.
        base.taskAudits = [ProjectTaskAudit(status: "interrupted")]
        var open = base, file = base
        open.taskAudits?.append(ProjectTaskAudit(model: "here", status: "completed"))
        file.taskAudits?[0].status = "completed"
        file.taskAudits?.append(ProjectTaskAudit(model: "elsewhere", status: "completed"))
        let merged = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: open, base: base)).project
        XCTAssertEqual(merged.taskAudits?.map(\.model), [nil, "elsewhere", "here"])
        XCTAssertEqual(merged.taskAudits?.first?.status, "completed")

        base.taskAudits = [ProjectTaskAudit(status: "running")]
        file = base
        file.taskAudits?[0].status = "interrupted"
        let running = try XCTUnwrap(ProjectReconciliation.merge(file: file, open: base, base: base))
        XCTAssertEqual(running.project.taskAudits?.first?.status, "running", "Another Mac can't end a task running here")
        XCTAssertFalse(running.needsSave, "Its end is saved, not each correction")
    }

    private func project() -> LADProject {
        let parts = [PartNode(id: "assembly", name: "Assembly", solidIndices: [], children: [
            PartNode(id: "body", name: "Body", solidIndices: [0])])]
        let revision = ProjectRevision(model: .bracket, partLayout: PartLayout(nodes: parts), parts: parts)
        return LADProject(messages: [ChatMessage(role: "user", content: "Make a bracket")], revisions: [revision],
                          selectedRevisionID: revision.id, projectID: UUID(), showGrid: true)
    }
}
