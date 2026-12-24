import XCTest
@testable import LAD

final class PartLayoutTests: XCTestCase {
    func testANameThatCannotBeSavedIsRefusedWithItsReason() throws {
        let nodes = [PartNode(id: "body", name: "Body", solidIndices: [0])]
        for (name, reason) in [("", "Enter a name."), (" \u{200D} ", "Enter a name."),
                               ("Lid\nTop", "Names cannot contain line breaks or control characters."),
                               ("Lid\u{202E}poT", "Names cannot contain line breaks or control characters."),
                               (String(repeating: "n", count: 161), "The name is too long.")] {
            var layout = PartLayout(nodes: nodes)
            for edit in [{ try layout.rename("body", to: name) }, { _ = try layout.createFolder(named: name) }] {
                XCTAssertThrowsError(try edit(), name.debugDescription) { XCTAssertEqual($0.localizedDescription, reason) }
            }
            XCTAssertEqual(layout, PartLayout(nodes: nodes))
        }
        for name in ["نمی\u{200C}خواهم", "क\u{94D}\u{200D}ष", "👩\u{200D}🔧 jig", String(repeating: "e\u{301}", count: 160)] {
            var layout = PartLayout(nodes: nodes)
            try layout.rename("body", to: name)
            try layout.createFolder(named: name)
            XCTAssertEqual(layout.nodes.map(\.name), [name, name])
            XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: 1))
        }
    }

    func testNestedFolderExpansionIsIndependentAndSurvivesMovesAndRenames() throws {
        var layout = PartLayout(nodes: [group("case", [group("inner", [part("base", 0)])]), group("pcb", [part("board", 1)])])
        try layout.setExpanded(false, for: "inner")
        try layout.setExpanded(false, for: "case")
        try layout.setExpanded(false, for: "case")
        XCTAssertEqual(layout.collapsedNodeIDs, ["case", "inner"], "Repeated collapse must not add duplicate IDs.")

        try layout.setExpanded(true, for: "case")
        XCTAssertEqual(layout.collapsedNodeIDs, ["inner"], "Opening a parent must preserve its child's own disclosure state.")
        try layout.move(["inner"], toParent: "pcb")
        try layout.rename("inner", to: "Internal assembly")
        XCTAssertEqual(layout.collapsedNodeIDs, ["inner"])
        XCTAssertEqual(find("pcb", in: layout)?.children?.map(\.id), ["board", "inner"])
        XCTAssertEqual(find("inner", in: layout)?.name, "Internal assembly")

        let folder = try layout.createFolder(named: "New folder")
        XCTAssertFalse(layout.collapsedNodeIDs.contains(folder), "New folders start expanded.")
        let original = layout
        XCTAssertThrowsError(try layout.setExpanded(false, for: "base")) { XCTAssertEqual($0 as? PartLayoutError, .invalidGroup("base")) }
        XCTAssertThrowsError(try layout.setExpanded(false, for: "missing")) { XCTAssertEqual($0 as? PartLayoutError, .unknownNode("missing")) }
        XCTAssertEqual(layout, original)
    }

    func testReconcileKeepsSurvivingFolderDisclosuresAndDropsRemovedOrConvertedGroups() throws {
        var layout = PartLayout(nodes: [group("case", [group("inner", [part("base", 0)])]),
                                        group("removed", [part("old", 1)]),
                                        group("converted", [part("former-child", 2)])])
        let userFolder = try layout.createFolder(named: "Manufacturing")
        try layout.move(["inner"], toParent: userFolder)
        for id in ["case", "inner", "removed", "converted", userFolder] { try layout.setExpanded(false, for: id) }
        let defaults = [group("case", [group("inner", [part("base", 0)]), part("new", 1)]),
                        part("converted", 2), group("new-group", [part("extra", 3)])]

        let updated = layout.reconciled(with: defaults)
        XCTAssertEqual(Set(updated.collapsedNodeIDs), ["case", "inner", userFolder])
        XCTAssertEqual(find(userFolder, in: updated)?.children?.map(\.id), ["inner"])
        XCTAssertFalse(updated.collapsedNodeIDs.contains("new-group"))
        XCTAssertFalse(find("converted", in: updated)?.isGroup ?? true)
    }

    func testUngroupRemovesOnlyItsOwnDisclosureState() throws {
        var layout = PartLayout(nodes: [group("case", [group("inner", [part("base", 0)])])])
        try layout.setExpanded(false, for: "case")
        try layout.setExpanded(false, for: "inner")
        try layout.ungroup("case")
        XCTAssertEqual(layout.collapsedNodeIDs, ["inner"])
        try layout.ungroup("inner")
        XCTAssertTrue(layout.collapsedNodeIDs.isEmpty)
    }

    func testMoveSkipsSelectedDescendantsAndPreservesTreeOrder() throws {
        var layout = PartLayout(nodes: [group("case", [part("base", 0), part("lid", 1)]), group("pcb", [part("board", 2)]), group("folder", [])])
        try layout.move(["case", "lid", "pcb"], toParent: "folder")
        XCTAssertEqual(layout.nodes.map(\.id), ["folder"])
        XCTAssertEqual(find("folder", in: layout)?.children?.map(\.id), ["case", "pcb"])
        XCTAssertEqual(find("case", in: layout)?.children?.map(\.id), ["base", "lid"])
        XCTAssertEqual(layout.movedNodeIDs, ["case", "pcb"])
        XCTAssertEqual(solids(layout), [0, 1, 2])
    }

    func testParentChangesExcludeItemsAlreadyInTheDestinationAndCarriedDescendants() {
        let layout = PartLayout(nodes: [group("case", [part("base", 0), part("lid", 1)]), part("board", 2), group("pcb", [])])
        XCTAssertEqual(layout.nodeIDsChangingParent(["base"], toParent: "case"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["board", "pcb"], toParent: nil), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["case", "base"], toParent: nil), [], "Descendants travel with their folder.")
        XCTAssertEqual(layout.nodeIDsChangingParent([], toParent: "case"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["base", "board"], toParent: "case"), ["board"])
        XCTAssertEqual(layout.nodeIDsChangingParent(["case", "lid", "board"], toParent: "pcb"), ["case", "board"])
        XCTAssertEqual(layout.nodeIDsChangingParent(["base"], toParent: nil), ["base"])
    }

    func testParentChangesRejectCyclesUnknownNodesAndNonFolderTargets() {
        let layout = PartLayout(nodes: [group("case", [group("inner", [part("base", 0)])]), part("board", 1)])
        XCTAssertEqual(layout.nodeIDsChangingParent(["case"], toParent: "inner"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["inner"], toParent: "inner"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["board"], toParent: "base"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["missing", "board"], toParent: nil), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["board"], toParent: "missing"), [])
        XCTAssertEqual(layout.nodeIDsChangingParent(["board"], toParent: "inner"), ["board"])
        XCTAssertEqual(layout.nodeIDsChangingParent(["inner"], toParent: nil), ["inner"])
    }

    func testMoveRejectsCyclesUnknownNodesAndNonFolderTargets() throws {
        var layout = PartLayout(nodes: [group("case", [group("inner", [part("base", 0)])])])
        let original = layout
        XCTAssertThrowsError(try layout.move(["case"], toParent: "inner")) { XCTAssertEqual($0 as? PartLayoutError, .recursiveMove) }
        XCTAssertThrowsError(try layout.move(["inner"], toParent: "inner")) { XCTAssertEqual($0 as? PartLayoutError, .recursiveMove) }
        XCTAssertThrowsError(try layout.move(["inner"], toParent: "base")) { XCTAssertEqual($0 as? PartLayoutError, .invalidParent("base")) }
        XCTAssertThrowsError(try layout.move(["missing"], toParent: nil))
        XCTAssertEqual(layout, original, "Rejected moves must leave the full layout untouched.")
    }

    func testReconcilePreservesUserPlacementAndNamesButUsesLatestGeometry() throws {
        let original = [group("case", [part("base", 0), part("lid", 1)]), group("pcb", [part("board", 2)])]
        var layout = PartLayout(nodes: original)
        let folder = try layout.createFolder(named: "Manufacturing")
        try layout.move(["base"], toParent: folder)
        try layout.rename("base", to: "Printed base")
        let defaults = [group("case", [part("lid", 10), part("base", 11), part("port", 12)]),
                        group("pcb", [part("board", 13), part("component", 14)])]
        let updated = layout.reconciled(with: defaults)
        XCTAssertEqual(find(folder, in: updated)?.children?.map(\.id), ["base"])
        XCTAssertEqual(find("base", in: updated)?.solidIndices, [11])
        XCTAssertEqual(find("base", in: updated)?.name, "Printed base")
        XCTAssertEqual(find("case", in: updated)?.children?.map(\.id), ["lid", "port"])
        XCTAssertEqual(find("pcb", in: updated)?.children?.map(\.id), ["board", "component"])
        XCTAssertEqual(updated.movedNodeIDs, ["base"])
        XCTAssertEqual(solids(updated), [10, 11, 12, 13, 14])
    }

    func testReconcileRestoresRemovedTargetFolderAncestryWithoutOldSolidIndices() throws {
        var layout = PartLayout(nodes: [group("assembly", [group("case", [part("base", 0)])])])
        try layout.move(["base"], toParent: "case")
        let updated = layout.reconciled(with: [group("new-group", [part("base", 8), part("new-part", 9)])])
        XCTAssertEqual(find("case", in: updated)?.children?.map(\.id), ["base"])
        XCTAssertEqual(find("assembly", in: updated)?.children?.map(\.id), ["case"])
        XCTAssertEqual(find("new-group", in: updated)?.children?.map(\.id), ["new-part"])
        XCTAssertEqual(solids(updated), [8, 9])
        XCTAssertTrue(find("case", in: updated)?.solidIndices.isEmpty == true)
    }

    func testDeletedPartsDropButEmptyUserFoldersPersist() throws {
        var layout = PartLayout(nodes: [group("case", [part("base", 0)])])
        let folder = try layout.createFolder(named: "Spare parts")
        try layout.move(["base"], toParent: folder)
        try layout.rename("base", to: "Old base")
        let updated = layout.reconciled(with: [group("case", [part("lid", 1)])])
        XCTAssertNil(find("base", in: updated))
        XCTAssertEqual(find(folder, in: updated)?.children, [])
        XCTAssertEqual(updated.userFolderIDs, [folder])
        XCTAssertTrue(updated.movedNodeIDs.isEmpty)
        XCTAssertTrue(updated.renamedNodes.isEmpty)
        XCTAssertEqual(solids(updated), [1])
    }

    func testExplicitPlacementOverrideClearsOnlyTheAllowedLocks() throws {
        var layout = PartLayout(nodes: [group("case", [part("base", 0), part("lid", 1)])])
        let folder = try layout.createFolder(named: "Printed parts")
        try layout.move(["base", "lid"], toParent: folder)
        let updated = layout.reconciled(with: [group("case", [part("base", 2), part("lid", 3)])], allowingPlacementChanges: ["base"])
        XCTAssertEqual(find("case", in: updated)?.children?.map(\.id), ["base"])
        XCTAssertEqual(find(folder, in: updated)?.children?.map(\.id), ["lid"])
        XCTAssertEqual(updated.movedNodeIDs, ["lid"])
    }

    func testReconcileBreaksDefaultCycleWithoutUndoingUserMove() throws {
        var layout = PartLayout(nodes: [group("a", [part("x", 0)]), group("b", [part("y", 1)])])
        try layout.move(["a"], toParent: "b")
        let updated = layout.reconciled(with: [group("a", [part("x", 2), group("b", [part("y", 3)])])])
        XCTAssertEqual(updated.nodes.map(\.id), ["b"])
        XCTAssertEqual(find("b", in: updated)?.children?.map(\.id), ["y", "a"])
        XCTAssertEqual(solids(updated), [2, 3])
    }

    func testAMovedPartThatBecomesAFolderOfOtherMovedPartsGivesWay() throws {
        var layout = PartLayout(nodes: [group("case", [part("arm", 0), part("pin", 1), part("cap", 2)])])
        try layout.move(["arm", "pin", "cap"], toParent: nil)
        let updated = layout.reconciled(with: [group("case", [group("arm", [part("pin", 0), part("cap", 1)])])])
        XCTAssertEqual(updated.nodes, [part("pin", 0), part("cap", 1)])
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(updated.nodes, solidCount: 2))

        // The same after ungrouping their folder.
        var ungrouped = PartLayout(nodes: [group("case", [part("arm", 0), part("pin", 1)])])
        try ungrouped.ungroup("case")
        XCTAssertEqual(ungrouped.reconciled(with: [group("case", [group("arm", [part("pin", 0)])])]).nodes, [part("pin", 0)])

        // With a part of its own, the folder stays where the user moved it.
        let grown = layout.reconciled(with: [group("case", [group("arm", [part("pin", 0), part("cap", 1), part("bolt", 2)])])])
        XCTAssertEqual(grown.nodes, [group("arm", [part("bolt", 2)]), part("pin", 0), part("cap", 1)])
        XCTAssertEqual(grown.movedNodeIDs, ["arm", "pin", "cap"])
    }

    func testAMovedPartStaysInTheUsersFolderWhenTheFolderAroundItMovesIntoThePart() throws {
        var layout = PartLayout(nodes: [group("case", [part("lid", 0)]), part("clip", 1)])
        let folder = try layout.createFolder(named: "Spares", parentID: "case")
        try layout.move(["clip"], toParent: folder)
        let updated = layout.reconciled(with: [group("clip", [part("case", 0), part("spring", 1)])])
        XCTAssertEqual(find(folder, in: updated)?.children?.map(\.id), ["clip"])
        XCTAssertEqual(updated.nodes.map(\.id), [folder])
        XCTAssertEqual(solids(updated), [0, 1])
    }

    func testReconcileKeepsTheUsersFoldersWithinTheDeepestNesting() throws {
        // Folders of the user's own, as deep as they go, around a part the
        // new version divides.
        var layout = PartLayout(nodes: [part("arm", 0)])
        var folders = [String]()
        for level in 1...PartNode.maximumDepth { folders.append(try layout.createFolder(named: "Level \(level)", parentID: folders.last)) }
        try layout.move(["arm"], toParent: folders.last)
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(layout.nodes, solidCount: 1))
        let divided = layout.reconciled(with: [group("arm", [group("inner", [part("pin", 0)]), part("cap", 1)])])
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(divided.nodes, solidCount: 2))
        XCTAssertEqual(find(folders.last!, in: divided)?.children?.map(\.id), ["pin", "cap"])
        XCTAssertEqual(divided.userFolderIDs, folders)

        // The folder they are in moves deeper: it gives way, and the user's stay as they are.
        var nested = PartLayout(nodes: [group("frame", [part("rail", 0)])])
        let outer = try nested.createFolder(named: "Outer", parentID: "frame"), inner = try nested.createFolder(named: "Inner", parentID: outer)
        try nested.move(["rail"], toParent: inner)
        let deep = (0..<PartNode.maximumDepth - 1).reversed().reduce(group("frame", [part("rail", 0)])) { group("level \($1)", [$0]) }
        let updated = nested.reconciled(with: [deep])
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(updated.nodes, solidCount: 1))
        XCTAssertEqual(find("frame", in: updated)?.children?.map(\.id), [outer])
        XCTAssertEqual(find(outer, in: updated)?.children?.map(\.id), [inner])
        XCTAssertEqual(find(inner, in: updated)?.children?.map(\.id), ["rail"])
    }

    func testReconcileKeepsWithinTheMostItems() throws {
        // A version with as many items as a design holds, and a folder of the user's.
        func version(_ solids: Int) -> [PartNode] { (0..<solids).map { group("folder \($0)", [part("part \($0)", $0)]) } }
        var layout = PartLayout(nodes: version(2))
        let folder = try layout.createFolder(named: "Printed")
        try layout.move(["folder 1"], toParent: folder)
        let updated = layout.reconciled(with: version(PartNode.maximumCount / 2))
        XCTAssertNoThrow(try ProjectStore.validatePartHierarchy(updated.nodes, solidCount: PartNode.maximumCount / 2))
        XCTAssertEqual(find(folder, in: updated)?.children, [group("folder 1", [part("part 1", 1)])])
    }

    /// Small random trees and changes by the user, over several versions.
    func testEveryReconciledLayoutIsValidAndKeepsTheUsersPlacements() throws {
        var random = SeededGenerator(state: 77), checked = 0
        for round in 0..<4_000 {
            // Every fourth round nests nearly as deeply as a design can.
            let deep = round % 4 == 3, names = (0..<(deep ? 40 : 7)).map { "item \($0)" }
            var (nodes, count) = tree(of: names, deep: deep, using: &random)
            guard (try? ProjectStore.validatePartHierarchy(nodes, solidCount: count)) != nil else { continue }
            var layout = PartLayout(nodes: nodes)
            for _ in 0..<3 {
                for _ in 0..<Int.random(in: 0...5, using: &random) {
                    var edited = layout
                    let items = layout.nodes.flatMap(\.flattened)
                    guard let item = items.randomElement(using: &random)?.id else { break }
                    let folder = items.filter(\.isGroup).randomElement(using: &random)?.id
                    switch Int.random(in: 0..<6, using: &random) {
                    case 0: _ = try edited.createFolder(named: "Folder", parentID: Bool.random(using: &random) ? folder : nil)
                    case 1: if let folder { try edited.ungroup(folder) }
                    case 2: try edited.rename(item, to: "Renamed")
                    default: try? edited.move([item], toParent: Bool.random(using: &random) ? folder : nil)
                    }
                    if (try? ProjectStore.validatePartHierarchy(edited.nodes, solidCount: count)) != nil { layout = edited }
                }
                (nodes, count) = tree(of: names, deep: deep, using: &random)
                guard (try? ProjectStore.validatePartHierarchy(nodes, solidCount: count)) != nil else { break }
                let released = Set(names.filter { _ in Int.random(in: 0..<8, using: &random) == 0 })
                let updated = layout.reconciled(with: nodes, allowingPlacementChanges: released)
                try ProjectStore.validatePartHierarchy(updated.nodes, solidCount: count)
                let was = parents(in: layout.nodes), now = parents(in: updated.nodes)
                let folders = Set(updated.nodes.flatMap(\.flattened).filter(\.isGroup).map(\.id) + [""])
                for id in layout.movedNodeIDs where !released.contains(id) {
                    guard let former = was[id], let current = now[id], folders.contains(former) else { continue }
                    XCTAssertEqual(current, former, "\(id) in round \(round)")
                    checked += 1
                }
                layout = updated
            }
        }
        XCTAssertGreaterThan(checked, 3_000)
    }

    func testUngroupPromotesChildrenAndDoesNotRecreateAnEmptyDefaultGroup() throws {
        let defaults = [part("other", 0), group("case", [part("base", 1), part("lid", 2)])]
        var layout = PartLayout(nodes: defaults)
        try layout.ungroup("case")
        XCTAssertEqual(layout.nodes.map(\.id), ["other", "base", "lid"])
        XCTAssertEqual(layout.movedNodeIDs, ["base", "lid"])
        let updated = layout.reconciled(with: defaults)
        XCTAssertEqual(updated.nodes.map(\.id), ["other", "base", "lid"])
        XCTAssertNil(find("case", in: updated))
        XCTAssertEqual(solids(updated), [0, 1, 2])
    }

    func testUngroupKeepsFolderOwnedGeometryAsALeaf() throws {
        let defaults = [PartNode(id: "case", name: "case", solidIndices: [0], children: [part("lid", 1)])]
        var layout = PartLayout(nodes: defaults)
        try layout.ungroup("case")
        XCTAssertEqual(layout.nodes.map(\.id), ["case", "lid"])
        XCTAssertFalse(try XCTUnwrap(find("case", in: layout)).isGroup)
        let updated = layout.reconciled(with: defaults)
        XCTAssertEqual(updated.nodes.map(\.id), ["case", "lid"])
        XCTAssertFalse(try XCTUnwrap(find("case", in: updated)).isGroup)
        XCTAssertEqual(solids(updated), [0, 1])
    }

    func testUngroupRemovesAnEmptyUserFolderAndItsMetadata() throws {
        var layout = PartLayout(nodes: [part("base", 0)])
        let folder = try layout.createFolder(named: "Empty")
        try layout.rename(folder, to: "Temporary")
        try layout.move([folder], toParent: nil)
        try layout.setExpanded(false, for: folder)
        try layout.ungroup(folder)
        XCTAssertEqual(layout.nodes.map(\.id), ["base"])
        XCTAssertTrue(layout.userFolderIDs.isEmpty)
        XCTAssertTrue(layout.movedNodeIDs.isEmpty)
        XCTAssertTrue(layout.renamedNodes.isEmpty)
        XCTAssertTrue(layout.collapsedNodeIDs.isEmpty)
    }

    func testCodableRoundTripAndDefaultsForOptionalEditingMetadata() throws {
        var layout = PartLayout(nodes: [part("base", 0)])
        let folder = try layout.createFolder(named: "  Printed parts  ")
        try layout.move(["base"], toParent: folder)
        try layout.rename("base", to: "  Bottom  ")
        try layout.setExpanded(false, for: folder)
        let data = try JSONEncoder().encode(layout)
        XCTAssertEqual(try JSONDecoder().decode(PartLayout.self, from: data), layout)
        let older = Data("{\"nodes\":[{\"id\":\"base\",\"name\":\"Base\",\"solidIndices\":[0]}]}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(PartLayout.self, from: older).movedNodeIDs, [])
        XCTAssertEqual(try JSONDecoder().decode(PartLayout.self, from: older).collapsedNodeIDs, [])
        XCTAssertEqual(find(folder, in: layout)?.name, "Printed parts")
        XCTAssertEqual(find("base", in: layout)?.name, "Bottom")
        XCTAssertThrowsError(try layout.rename("base", to: " \n"))
    }

    func testReusedUserFolderKeepsCurrentGeometryOwnership() throws {
        var layout = PartLayout(nodes: [])
        let folder = try layout.createFolder(named: "Case")
        let defaults = [PartNode(id: folder, name: "Generated case", solidIndices: [0], children: nil)]
        let updated = layout.reconciled(with: defaults)
        let reused = try XCTUnwrap(find(folder, in: updated))
        XCTAssertEqual(reused.solidIndices, [0])
        XCTAssertEqual(reused.children, [])
        XCTAssertTrue(reused.isGroup)
        XCTAssertEqual(reused.name, "Case")
        XCTAssertEqual(updated.userFolderIDs, [folder])
        XCTAssertEqual(updated.nodes.flatMap { Array($0.allSolidIndices) }, [0])
        let repeated = updated.reconciled(with: defaults)
        XCTAssertEqual(repeated, updated, "Body ownership must not erase the persistent folder on a later rebuild.")
    }

    func testGenericPartRemappingKeepsMovedPlacementAndRenameOnSameProgramRebuild() throws {
        var layout = PartLayout(nodes: [part("solid/0", 0), part("solid/1", 1)])
        let folder = try layout.createFolder(named: "Printing")
        try layout.move(["solid/0"], toParent: folder)
        try layout.rename("solid/0", to: "Printed base")
        try layout.setExpanded(false, for: folder)
        let defaults = [group("case", [part("case/base", 0), part("case/lid", 1)])]
        let migrated = layout.remappingGenericParts(to: defaults)
        XCTAssertNil(find("solid/0", in: migrated))
        XCTAssertEqual(migrated.movedNodeIDs, ["case/base"])
        XCTAssertEqual(migrated.renamedNodes, ["case/base": "Printed base"])
        XCTAssertEqual(migrated.userFolderIDs, [folder])
        XCTAssertEqual(migrated.collapsedNodeIDs, [folder])
        let updated = migrated.reconciled(with: defaults)
        XCTAssertEqual(find(folder, in: updated)?.children?.map(\.id), ["case/base"])
        XCTAssertEqual(find("case/base", in: updated)?.name, "Printed base")
        XCTAssertEqual(find("case", in: updated)?.children?.map(\.id), ["case/lid"])
        XCTAssertEqual(solids(updated), [0, 1])
        XCTAssertEqual(updated.collapsedNodeIDs, [folder])
    }

    func testGenericRemappingNeverMatchesNamedPartsByIndexAlone() throws {
        var layout = PartLayout(nodes: [part("old/base", 0)])
        try layout.rename("old/base", to: "Named base")
        XCTAssertEqual(layout.remappingGenericParts(to: [part("different/part", 0)]), layout)
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    /// A program's parts, with some of these names, and how many solids they have.
    private func tree(of names: [String], deep: Bool, using random: inout SeededGenerator) -> ([PartNode], Int) {
        var parents = [String: String](), groups = [String](), solids = 0
        let names = Array(names.shuffled(using: &random).prefix(Int.random(in: 1...names.count, using: &random)))
        for name in names {
            let nests = Int.random(in: 0..<20, using: &random) < (deep ? 19 : 10)
            if nests { parents[name] = deep ? groups.last : groups.randomElement(using: &random) }
            if Int.random(in: 0..<20, using: &random) < (deep ? 19 : 8) { groups.append(name) }
        }
        func children(of parent: String?) -> [PartNode] {
            names.filter { parents[$0] == parent }.map { name in
                let isGroup = groups.contains(name)
                let own = isGroup ? Int.random(in: 0..<4, using: &random) / 3 : Int.random(in: 1...2, using: &random)
                defer { solids += own }
                return PartNode(id: name, name: name, solidIndices: Array(solids..<solids + own), children: isGroup ? [] : nil)
            }.map { node in
                var node = node
                if node.isGroup { node.children = children(of: node.id) }
                return node
            }
        }
        let nodes = children(of: nil)
        return (nodes, solids)
    }

    /// The folder each item is in, empty outside of any.
    private func parents(in nodes: [PartNode], _ parent: String = "") -> [String: String] {
        nodes.reduce(into: [:]) { result, node in
            result[node.id] = parent
            result.merge(parents(in: node.children ?? [], node.id)) { first, _ in first }
        }
    }

    private func part(_ id: String, _ solid: Int) -> PartNode {
        PartNode(id: id, name: id, solidIndices: [solid], children: nil)
    }

    private func group(_ id: String, _ children: [PartNode]) -> PartNode {
        PartNode(id: id, name: id, solidIndices: [], children: children)
    }

    private func find(_ id: String, in layout: PartLayout) -> PartNode? {
        layout.nodes.flatMap(\.flattened).first { $0.id == id }
    }

    private func solids(_ layout: PartLayout) -> Set<Int> {
        Set(layout.nodes.flatMap { $0.allSolidIndices })
    }
}
