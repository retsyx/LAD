import AppKit
import SwiftUI
import XCTest
@testable import LAD

/// The library pane's search lists the items a name finds, without changing
/// the open folders the design saves.
final class ProjectLibrarySearchTests: XCTestCase {
    private static let pdf = Data("%PDF-1.7\n1 0 obj << >> endobj\n%%EOF\n".utf8)

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-library-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url); ProjectPackage.clearSessionCache() }
        return url
    }

    /// Hardware holds Motors, with two documents, and Screws.pdf; Memory
    /// holds two notes; Notes.md is at the top level.
    private func library(startingFrom library: ProjectLibrary = ProjectLibrary()) throws -> ProjectLibrary {
        var library = library
        let motors = try XCTUnwrap(try library.folder(atPath: ["Hardware", "Motors"], creatingFor: .user))
        try library.addDocument(named: "Driver.pdf", data: Self.pdf, in: motors, by: .agent)
        try library.addDocument(named: "Stepper motor.pdf", data: Self.pdf, in: motors, by: .user)
        try library.addDocument(named: "Screws.pdf", data: Self.pdf, in: try library.item(atPath: "Hardware")?.id, by: .user)
        let memory = try XCTUnwrap(try library.folder(atPath: ["Memory"], creatingFor: .lad))
        try library.addDocument(named: "Motor choice.md", data: Data("Notes".utf8), in: memory, by: .agent)
        try library.addDocument(named: "Plan.md", data: Data("Notes".utf8), in: memory, by: .agent)
        try library.addDocument(named: "Notes.md", data: Data("Notes".utf8), in: nil, by: .user)
        return library
    }

    private func id(_ path: String, in library: ProjectLibrary) throws -> UUID {
        try XCTUnwrap(try library.item(atPath: path)?.id, path)
    }

    /// The listed items as indented names, each folder's inside it.
    private func listing(_ contents: ProjectLibraryOutlineContents, in folderID: UUID? = nil, level: Int = 0) -> [String] {
        (contents.children[folderID] ?? []).flatMap { item in
            [String(repeating: " ", count: level) + item.name] + (item.isFolder ? listing(contents, in: item.id, level: level + 1) : [])
        }
    }

    // MARK: What a search lists

    func testASearchListsFoundItemsTheFoldersAroundThemAndWhatAFoundFolderHolds() throws {
        let library = try library()
        func names(_ ids: Set<UUID>) -> Set<String> { Set(ids.compactMap { library.item($0)?.name }) }

        // Motors is found and holds a found document, so it lists all it holds.
        var contents = ProjectLibraryOutlineContents(library: library, query: "motor")
        XCTAssertTrue(contents.isSearch)
        XCTAssertEqual(listing(contents), ["Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", "Memory", " Motor choice.md"])
        XCTAssertEqual(names(contents.foundIDs), ["Motors", "Stepper motor.pdf", "Motor choice.md"])
        XCTAssertEqual(names(contents.openedFolderIDs), ["Hardware", "Motors", "Memory"], "Folders open so that every found item shows.")
        XCTAssertTrue(contents.lists(try id("Hardware/Motors/Driver.pdf", in: library)))
        XCTAssertFalse(contents.lists(try id("Hardware/Screws.pdf", in: library)))
        XCTAssertFalse(contents.lists(try id("Notes.md", in: library)))

        contents = ProjectLibraryOutlineContents(library: library, query: "screws")
        XCTAssertEqual(listing(contents), ["Hardware", " Screws.pdf"])
        XCTAssertEqual(names(contents.openedFolderIDs), ["Hardware"])

        // A found folder lists everything inside it, for when the user opens it.
        contents = ProjectLibraryOutlineContents(library: library, query: "hardware")
        XCTAssertEqual(listing(contents), ["Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", " Screws.pdf"])
        XCTAssertEqual(names(contents.foundIDs), ["Hardware"])
        XCTAssertTrue(contents.openedFolderIDs.isEmpty)

        contents = ProjectLibraryOutlineContents(library: library, query: "gearbox")
        XCTAssertTrue(contents.isSearch)
        XCTAssertTrue(contents.children.isEmpty)
        XCTAssertTrue(contents.listedIDs.isEmpty)
        XCTAssertFalse(ProjectLibraryOutlineContents.finds("gearbox", in: library))
        XCTAssertTrue(ProjectLibraryOutlineContents.finds("screws", in: library))
    }

    func testASearchIgnoresCaseDiacriticsAndWhitespaceAroundItsText() throws {
        var library = ProjectLibrary()
        try library.addDocument(named: "Café menu.pdf", data: Self.pdf, in: nil, by: .user)
        try library.addDocument(named: "Resume.pdf", data: Self.pdf, in: nil, by: .user)
        try library.addDocument(named: "Menu notes.md", data: Data("Notes".utf8), in: nil, by: .user)
        func found(_ query: String) -> [String] { listing(ProjectLibraryOutlineContents(library: library, query: query)) }
        XCTAssertEqual(found("CAFE"), ["Café menu.pdf"])
        XCTAssertEqual(found("résumé"), ["Resume.pdf"])
        XCTAssertEqual(found("  menu \n"), ["Café menu.pdf", "Menu notes.md"])
        XCTAssertEqual(found("menu notes"), ["Menu notes.md"], "Whitespace inside the text is part of it.")
        XCTAssertEqual(found("notes menu"), [])

        // Only whitespace searches for nothing.
        for blank in ["", " ", "\n\t "] {
            let contents = ProjectLibraryOutlineContents(library: library, query: blank)
            XCTAssertFalse(contents.isSearch)
            XCTAssertNil(ProjectLibraryOutlineContents.searchText(blank))
            XCTAssertEqual(listing(contents), ["Café menu.pdf", "Menu notes.md", "Resume.pdf"])
            XCTAssertFalse(ProjectLibraryOutlineContents.finds(blank, in: library))
        }
    }

    func testWithoutASearchTheOutlineListsTheWholeLibraryInNameOrder() throws {
        var library = try library()
        for name in ["part 2.md", "Part 10.md", "alpha part.md"] {
            try library.addDocument(named: name, data: Data("Notes".utf8), in: nil, by: .user)
        }
        let whole = ProjectLibraryOutlineContents(library: library)
        XCTAssertFalse(whole.isSearch)
        XCTAssertTrue(whole.foundIDs.isEmpty)
        XCTAssertTrue(whole.openedFolderIDs.isEmpty)
        XCTAssertEqual(whole.listedIDs, Set(library.items.map(\.id)))
        XCTAssertEqual(listing(whole), ["alpha part.md", "Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", " Screws.pdf",
                                        "Memory", " Motor choice.md", " Plan.md", "Notes.md", "part 2.md", "Part 10.md"])
        // What a search lists keeps that order.
        XCTAssertEqual(listing(ProjectLibraryOutlineContents(library: library, query: "part")), ["alpha part.md", "part 2.md", "Part 10.md"])
        XCTAssertEqual(listing(ProjectLibraryOutlineContents(library: library, query: "r")),
                       ["alpha part.md", "Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", " Screws.pdf",
                        "Memory", " Motor choice.md", " Plan.md", "part 2.md", "Part 10.md"])
    }

    // MARK: The pane

    /// The library pane of a new design holding `library()`.
    @MainActor
    private final class Pane {
        let state: AppState
        let controller = ProjectLibraryPanelController()
        private(set) var outline: ProjectLibraryOutlineView!

        init(state: AppState) { self.state = state }

        var panel: NSPanel { controller.panel! }

        private func descendants(_ view: NSView?) -> [NSView] {
            guard let view else { return [] }
            return [view] + view.subviews.flatMap(descendants)
        }

        func settle(_ duration: Duration = .milliseconds(20)) async {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            try? await Task.sleep(for: duration)
        }

        func wait(_ message: String, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < deadline { await settle() }
            XCTAssertTrue(condition(), message, file: file, line: line)
        }

        /// Shows the pane and waits for its outline to list the library.
        func show() async throws {
            controller.show(state: state, owner: nil)
            outline = nil
            await wait("The pane shows its outline.") {
                outline = descendants(panel.contentView).compactMap { $0 as? ProjectLibraryOutlineView }.first
                return outline.map { $0.numberOfRows > 0 } ?? false
            }
            _ = try XCTUnwrap(outline)
        }

        var field: NSTextField? {
            descendants(panel.contentView).compactMap { $0 as? NSTextField }.first { $0.placeholderString == "Search" }
        }

        func item(_ row: Int) -> ProjectLibraryItem? {
            (outline.item(atRow: row) as? ProjectLibraryOutline.Coordinator.Node).flatMap { state.library.item($0.id) }
        }

        /// The rows as indented names.
        var rows: [String] {
            (0..<outline.numberOfRows).map { String(repeating: " ", count: outline.level(forRow: $0)) + (item($0)?.name ?? "?") }
        }

        var selection: [String] { outline.selectedRowIndexes.compactMap { item($0)?.name } }

        func row(_ name: String) throws -> Int {
            try XCTUnwrap((0..<outline.numberOfRows).first { item($0)?.name == name }, "No row for \(name)")
        }

        func node(_ name: String) throws -> Any { try XCTUnwrap(outline.item(atRow: try row(name))) }

        func select(_ name: String) throws { outline.selectRowIndexes([try row(name)], byExtendingSelection: false) }

        func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16, windowNumber: Int? = nil) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber ?? panel.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }

        var searchHasFocus: Bool {
            guard let editor = field?.currentEditor() else { return false }
            return panel.firstResponder === editor
        }

        /// Command-F, as the application offers it to the pane before its menus.
        func find() async throws -> NSTextView {
            XCTAssertTrue(outline.performKeyEquivalent(with: try key("f", .command, code: 3)), "Command-F searches the library.")
            await wait("Command-F focuses the search field.") { searchHasFocus }
            return try XCTUnwrap(field?.currentEditor() as? NSTextView)
        }

        /// Replaces the search field's text as typing does.
        func search(_ text: String) async throws {
            let editor = try await find()
            editor.selectAll(nil)
            if text.isEmpty { editor.delete(nil) } else { editor.insertText(text, replacementRange: editor.selectedRange()) }
        }

        /// A real key press on the pane, as its focused view receives it.
        func press(_ characters: String, code: UInt16) throws {
            NSApp.postEvent(try key(characters, code: code), atStart: true)
            let event = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true))
            panel.sendEvent(event)
        }

        func expect(rows expected: [String], _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while rows != expected, ContinuousClock.now < deadline { await settle() }
            XCTAssertEqual(rows, expected, message, file: file, line: line)
        }
    }

    @MainActor
    private func pane() async throws -> Pane {
        TestScreen.hold()
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        try state.libraryConnection().update(try library(startingFrom: state.library))
        let pane = Pane(state: state)
        try await pane.show()
        return pane
    }

    private static let topLevel = ["Components", "Hardware", "Manufacturing", "Materials", "Memory", "Notes.md", "References", "Requirements"]
    private static let motor = ["Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", "Memory", " Motor choice.md"]

    @MainActor
    func testTypingListsWhatTheSearchFindsAndLeavesTheSavedOpenFoldersAlone() async throws {
        let pane = try await pane()
        defer { pane.controller.close() }
        let state = pane.state, outline = try XCTUnwrap(pane.outline)
        let memory = try id("Memory", in: state.library)
        XCTAssertEqual(pane.rows, Self.topLevel)
        XCTAssertEqual(pane.field?.stringValue, "")
        outline.expandItem(try pane.node("Memory"))
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory])
        try pane.select("Motor choice.md")

        // Folders open so that every found item shows.
        try await pane.search("motor")
        await pane.expect(rows: Self.motor)
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory], "A search opens folders without the design keeping them open.")
        XCTAssertEqual(pane.selection, ["Motor choice.md"], "A selected item the search lists stays selected.")

        // Closing and opening folders during a search is the search's alone.
        outline.collapseItem(try pane.node("Memory"))
        outline.collapseItem(try pane.node("Hardware"))
        XCTAssertEqual(pane.rows, ["Hardware", "Memory"])
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory])
        outline.expandItem(try pane.node("Hardware"))
        XCTAssertEqual(pane.rows, ["Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf", "Memory"], "Motors, left open, opens with it.")
        outline.collapseItem(try pane.node("Hardware"), collapseChildren: true)
        outline.expandItem(try pane.node("Hardware"))
        XCTAssertEqual(pane.rows, ["Hardware", " Motors", "Memory"])
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory])

        // The library changing under a search keeps folders as the user left them.
        var library = state.library
        try library.addDocument(named: "Motor mount.pdf", data: Self.pdf, in: try id("Components", in: library), by: .agent)
        try state.libraryConnection().update(library)
        await pane.expect(rows: ["Components", " Motor mount.pdf", "Hardware", " Motors", "Memory"])

        // Other text is another search, which opens what it finds.
        try await pane.search("motor c")
        await pane.expect(rows: ["Memory", " Motor choice.md"])
        try await pane.search("hardware")
        await pane.expect(rows: ["Hardware"], "A found folder opens only when the user opens it.")
        outline.expandItem(try pane.node("Hardware"))
        XCTAssertEqual(pane.rows, ["Hardware", " Motors", " Screws.pdf"])
        try await pane.search("gearbox")
        await pane.expect(rows: [])
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory])

        // Clearing the search shows the folders the design keeps open.
        try await pane.search("motor c")
        await pane.expect(rows: ["Memory", " Motor choice.md"])
        try pane.select("Motor choice.md")
        try await pane.search("")
        await pane.expect(rows: ["Components", "Hardware", "Manufacturing", "Materials", "Memory", " Motor choice.md", " Plan.md",
                                 "Notes.md", "References", "Requirements"])
        XCTAssertEqual(pane.selection, ["Motor choice.md"])
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory])
        // Without a search the design keeps what the user opens.
        outline.expandItem(try pane.node("Hardware"))
        XCTAssertEqual(state.libraryExpandedFolderIDs, [memory, try id("Hardware", in: state.library)])
        await state.prepareToQuit()
    }

    @MainActor
    func testKeysMoveBetweenTheSearchFieldAndTheList() async throws {
        let pane = try await pane()
        defer { pane.controller.close() }
        let outline = try XCTUnwrap(pane.outline), panel = pane.panel
        XCTAssertFalse(pane.searchHasFocus)
        // Command-F in another window is not the library's.
        XCTAssertFalse(outline.performKeyEquivalent(with: try pane.key("f", .command, code: 3, windowNumber: 0)))
        XCTAssertFalse(pane.searchHasFocus)

        try await pane.search("motor")
        await pane.expect(rows: Self.motor)
        XCTAssertTrue(pane.selection.isEmpty)

        // Down Arrow moves to the list at the first found item, past the folder around it.
        try pane.press(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125)
        await pane.wait("Down Arrow moves to the list.") { panel.firstResponder === outline }
        XCTAssertEqual(pane.selection, ["Motors"])
        XCTAssertEqual(pane.field?.stringValue, "motor")

        // Return does too, and both keep a selection.
        try pane.select("Stepper motor.pdf")
        _ = try await pane.find()
        XCTAssertEqual(pane.field?.stringValue, "motor", "Command-F keeps the search.")
        try pane.press("\r", code: 36)
        await pane.wait("Return moves to the list.") { panel.firstResponder === outline }
        XCTAssertEqual(pane.selection, ["Stepper motor.pdf"])
        outline.deselectAll(nil)
        _ = try await pane.find()
        try pane.press("\r", code: 36)
        await pane.wait("Return moves to the list.") { panel.firstResponder === outline }
        XCTAssertEqual(pane.selection, ["Motors"])

        // Escape clears the search, then returns to the list. The pane stays.
        _ = try await pane.find()
        try pane.press("\u{1b}", code: 53)
        await pane.wait("Escape clears the search.") { pane.field?.stringValue == "" }
        XCTAssertTrue(pane.searchHasFocus)
        await pane.expect(rows: Self.topLevel)
        try pane.press("\u{1b}", code: 53)
        await pane.wait("Escape with nothing to clear returns to the list.") { panel.firstResponder === outline }
        XCTAssertTrue(pane.controller.isVisible)

        // Without a search, Return moves to the first item.
        outline.deselectAll(nil)
        _ = try await pane.find()
        try pane.press("\r", code: 36)
        await pane.wait("Return moves to the list.") { panel.firstResponder === outline }
        XCTAssertEqual(pane.selection, ["Components"])
        await pane.state.prepareToQuit()
    }

    @MainActor
    func testRevealingAnItemTheSearchHidesEndsTheSearchAndHidingThePaneDoesToo() async throws {
        let pane = try await pane()
        defer { pane.controller.close() }
        let state = pane.state, controller = pane.controller
        try await pane.search("motor")
        await pane.expect(rows: Self.motor)

        // An item the search lists is revealed in it.
        controller.reveal(try id("Hardware/Motors/Driver.pdf", in: state.library), state: state, owner: nil)
        await pane.wait("The listed document is selected.") { pane.selection == ["Driver.pdf"] }
        XCTAssertEqual(pane.field?.stringValue, "motor")
        XCTAssertEqual(pane.rows, Self.motor)
        XCTAssertEqual(state.libraryExpandedFolderIDs, [])

        // One it hides ends the search, as a response's document button needs.
        controller.reveal(try id("Memory/Plan.md", in: state.library), state: state, owner: nil)
        await pane.wait("The hidden document is selected.") { pane.selection == ["Plan.md"] }
        await pane.wait("The search ended.") { pane.field?.stringValue == "" }
        XCTAssertEqual(pane.rows, ["Components", "Hardware", "Manufacturing", "Materials", "Memory", " Motor choice.md", " Plan.md",
                                   "Notes.md", "References", "Requirements"])

        // A search ends with the pane's showing.
        try await pane.search("screws")
        await pane.expect(rows: ["Hardware", " Screws.pdf"])
        controller.hide()
        try await pane.show()
        await pane.wait("The pane shows its search field.") { pane.field != nil }
        XCTAssertEqual(pane.field?.stringValue, "")
        await pane.expect(rows: ["Components", "Hardware", "Manufacturing", "Materials", "Memory", " Motor choice.md", " Plan.md",
                                 "Notes.md", "References", "Requirements"])
        // The list, not the field above it, has the keyboard when the pane shows again.
        await pane.wait("The list has the keyboard.") { pane.panel.firstResponder === pane.outline }

        // Revealing a hidden pane's document while it searched shows the document too.
        try await pane.search("screws")
        await pane.expect(rows: ["Hardware", " Screws.pdf"])
        controller.hide()
        controller.reveal(try id("Notes.md", in: state.library), state: state, owner: nil)
        try await pane.show()
        await pane.wait("The document is selected.") { pane.selection == ["Notes.md"] }
        XCTAssertEqual(pane.field?.stringValue, "")
        await state.prepareToQuit()
    }

    @MainActor
    func testRenamingAndDeletingWorkDuringASearch() async throws {
        let pane = try await pane()
        defer { pane.controller.close() }
        let state = pane.state, outline = try XCTUnwrap(pane.outline), panel = pane.panel
        try await pane.search("motor")
        await pane.expect(rows: Self.motor)

        // Rename, from the row's context menu. A name the search no longer finds leaves the list.
        let choice = try id("Memory/Motor choice.md", in: state.library)
        let row = try pane.row("Motor choice.md")
        let point = outline.convert(NSPoint(x: outline.rect(ofRow: row).midX, y: outline.rect(ofRow: row).midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(outline.menu(for: click))
        menu.delegate?.menuNeedsUpdate?(menu)
        let rename = try XCTUnwrap(menu.items.first { $0.title == "Rename" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(rename.action), to: rename.target, from: rename))
        let name = try XCTUnwrap((outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView)?.textField)
        await pane.wait("The name is edited in place.") { name.currentEditor() != nil }
        let editor = try XCTUnwrap(name.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("Selection.md", replacementRange: editor.selectedRange())
        XCTAssertTrue(panel.makeFirstResponder(outline))
        XCTAssertEqual(state.library.item(choice)?.name, "Selection.md")
        await pane.expect(rows: ["Hardware", " Motors", "  Driver.pdf", "  Stepper motor.pdf"])
        XCTAssertEqual(pane.field?.stringValue, "motor")

        // Delete asks, then deletes.
        let stepper = try id("Hardware/Motors/Stepper motor.pdf", in: state.library)
        try pane.select("Stepper motor.pdf")
        outline.keyDown(with: try pane.key("\u{7F}", code: 51))
        await pane.wait("Delete asks first.") { panel.attachedSheet != nil }
        let sheet = try XCTUnwrap(panel.attachedSheet)
        func buttons(_ view: NSView?) -> [NSButton] {
            guard let view else { return [] }
            return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
        }
        try XCTUnwrap(buttons(sheet.contentView).first { $0.title == "Delete" }).performClick(nil)
        await pane.wait("The document is deleted.") { state.library.item(stepper) == nil }
        await pane.expect(rows: ["Hardware", " Motors", "  Driver.pdf"])

        // A new folder is revealed, ending a search that hides it.
        let folder = try state.createLibraryFolder(named: "Bearings", in: nil)
        pane.controller.reveal(folder, state: state, owner: nil)
        await pane.wait("The new folder is selected.") { pane.selection == ["Bearings"] }
        XCTAssertEqual(pane.field?.stringValue, "")
        await state.prepareToQuit()
    }

    @MainActor
    func testDroppingAndMovingItemsWorkDuringASearch() async throws {
        let pane = try await pane()
        defer { pane.controller.close() }
        let state = pane.state, outline = try XCTUnwrap(pane.outline)
        let coordinator = try XCTUnwrap(outline.dataSource as? ProjectLibraryOutline.Coordinator)
        try await pane.search("motor")
        await pane.expect(rows: Self.motor)

        // A file from Finder dropped on a found folder is added and listed in it.
        let file = try temporaryDirectory().appendingPathComponent("Gearbox.pdf")
        try Self.pdf.write(to: file)
        let drop = FinderDrag([file])
        defer { drop.draggingPasteboard.releaseGlobally() }
        XCTAssertEqual(coordinator.outlineView(outline, validateDrop: drop, proposedItem: try pane.node("Motors"), proposedChildIndex: 0), .copy)
        XCTAssertTrue(coordinator.outlineView(outline, acceptDrop: drop, item: try pane.node("Motors"), childIndex: NSOutlineViewDropOnItemIndex))
        await pane.expect(rows: ["Hardware", " Motors", "  Driver.pdf", "  Gearbox.pdf", "  Stepper motor.pdf", "Memory", " Motor choice.md"])
        XCTAssertNotNil(try state.library.item(atPath: "Hardware/Motors/Gearbox.pdf"))

        // A listed item dragged onto another folder moves there.
        let choice = try pane.node("Motor choice.md")
        let writer = try XCTUnwrap(coordinator.outlineView(outline, pasteboardWriterForItem: choice))
        let move = FinderDrag([writer], from: outline)
        defer { move.draggingPasteboard.releaseGlobally() }
        XCTAssertEqual(coordinator.outlineView(outline, validateDrop: move, proposedItem: try pane.node("Hardware"), proposedChildIndex: 0), .move)
        XCTAssertTrue(coordinator.outlineView(outline, acceptDrop: move, item: try pane.node("Hardware"), childIndex: NSOutlineViewDropOnItemIndex))
        XCTAssertNotNil(try state.library.item(atPath: "Hardware/Motor choice.md"))
        await pane.expect(rows: ["Hardware", " Motor choice.md", " Motors", "  Driver.pdf", "  Gearbox.pdf", "  Stepper motor.pdf"])
        XCTAssertEqual(pane.selection, ["Motor choice.md"])
        XCTAssertEqual(pane.field?.stringValue, "motor")
        XCTAssertEqual(state.libraryExpandedFolderIDs, [], "Folders a drop opens during a search are the search's.")
        await state.prepareToQuit()
    }

    // MARK: Drawing

    /// The view drawn whole at a scale, in its window's color space.
    @MainActor
    private func render(_ view: NSView, scale: CGFloat) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let reference = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((view.bounds.width * scale).rounded(.up)),
            pixelsHigh: Int((view.bounds.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: reference.colorSpace))
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// What the pane's header draws, measured in points from its left edge.
    private struct Header {
        /// The runs of columns that draw something, left to right.
        var runs: [ClosedRange<Double>]
        /// The columns the bright text of the first run, the title's, spans.
        var title: ClosedRange<Double>?
        /// The color inside the search field, at its trailing end.
        var fieldFill: [Int]?
        var background: [Int]
    }

    /// Reads the header band of the pane drawn at `scale`: pixels count by
    /// their centers, and columns closer than 8 points are one run.
    @MainActor
    private func header(of panel: NSPanel, scale: CGFloat) throws -> Header {
        let view = try XCTUnwrap(panel.contentView)
        let image = try render(view, scale: scale)
        let data = try XCTUnwrap(image.bitmapData)
        let first = image.bitmapFormat.contains(.alphaFirst) ? 1 : 0, step = image.bitsPerPixel / 8
        func color(_ x: Int, _ y: Int) -> [Int] {
            let offset = y * image.bytesPerRow + x * step + first
            return [Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2])]
        }
        let background = color(2, 2)
        // Between the header's padding and its divider.
        let band = (0..<image.pixelsHigh).filter { (10.0...54.0).contains((Double($0) + 0.5) / scale) }
        var drawn = [Double](), bright = [Double]()
        for x in 0..<image.pixelsWide {
            let colors = band.map { color(x, $0) }
            let center = (Double(x) + 0.5) / scale
            if colors.contains(where: { zip($0, background).contains { abs($0 - $1) > 6 } }) { drawn.append(center) }
            if colors.contains(where: { $0.allSatisfy { $0 > 190 } }) { bright.append(center) }
        }
        var runs = [ClosedRange<Double>]()
        for column in drawn {
            if let last = runs.last, column - last.upperBound < 8 { runs[runs.count - 1] = last.lowerBound...column }
            else { runs.append(column...column) }
        }
        var fill: [Int]?
        if runs.count > 1 {
            let x = Int((runs[1].upperBound - 5) * scale), y = Int(32 * scale)
            fill = color(x, y)
        }
        let title = runs.first.map { run in bright.filter(run.contains) } ?? []
        return Header(runs: runs, title: title.first.flatMap { low in title.last.map { low...$0 } }, fieldFill: fill, background: background)
    }

    @MainActor
    func testTheHeaderDrawsItsTitleSearchFieldAndButtonsApartAtThePanesMinimumWidth() async throws {
        TestScreen.hold()
        // The pane is dark, also while the system's appearance is light.
        let appearance = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        defer { NSApplication.shared.appearance = appearance }
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        var model = ModelSpec.bracket
        model.title = "A design whose name is far longer than the room the library pane's header has for it at any width"
        state.revisions = [ProjectRevision(model: model)]
        XCTAssertEqual(state.projectDisplayName, model.title)
        let pane = Pane(state: state)
        try await pane.show()
        defer { pane.controller.close() }
        let panel = pane.panel
        let minimum = panel.contentMinSize.width
        XCTAssertEqual(minimum, 460)

        for scale in [1.0, 2.0] as [CGFloat] {
            panel.setContentSize(NSSize(width: 900, height: 320))
            await pane.settle(.milliseconds(100))
            let wide = try header(of: panel, scale: scale)
            panel.setContentSize(NSSize(width: minimum, height: panel.contentMinSize.height))
            await pane.settle(.milliseconds(100))
            XCTAssertEqual(panel.contentView?.bounds.width, minimum)
            let narrow = try header(of: panel, scale: scale)
            let pixel = 1 / Double(scale)

            // The title block, the search field, Add Documents and New Folder.
            XCTAssertEqual(narrow.runs.count, 4, "At \(scale)x the header draws four things apart: \(narrow.runs)")
            XCTAssertEqual(wide.runs.count, 4, "At \(scale)x the wide header draws four things apart: \(wide.runs)")
            guard narrow.runs.count == 4, wide.runs.count == 4 else { continue }
            func width(_ run: ClosedRange<Double>) -> Double { run.upperBound - run.lowerBound + pixel }
            let title = narrow.runs[0], field = narrow.runs[1], add = narrow.runs[2], folder = narrow.runs[3]
            XCTAssertEqual(title.lowerBound, 17, accuracy: 2.5, "The title keeps the header's padding at \(scale)x.")
            XCTAssertEqual(width(field), 200, accuracy: 2 * pixel, "The search field keeps its width at \(scale)x.")
            XCTAssertGreaterThanOrEqual(field.lowerBound - title.upperBound, 14, "The design's name ends before the field at \(scale)x.")
            XCTAssertGreaterThanOrEqual(add.lowerBound - field.upperBound, 10)
            XCTAssertGreaterThanOrEqual(folder.lowerBound - add.upperBound, 10)
            XCTAssertEqual(Double(minimum) - folder.upperBound, 900 - wide.runs[3].upperBound, accuracy: pixel,
                           "The buttons keep the header's padding at \(scale)x.")
            XCTAssertLessThanOrEqual(folder.upperBound, Double(minimum) - 14)
            XCTAssertEqual(width(add), width(wide.runs[2]), accuracy: 2 * pixel, "Add Documents draws whole at \(scale)x.")
            XCTAssertEqual(width(folder), width(wide.runs[3]), accuracy: 2 * pixel, "New Folder draws whole at \(scale)x.")

            // "Library" draws whole, left of the field.
            let narrowTitle = try XCTUnwrap(narrow.title), wideTitle = try XCTUnwrap(wide.title)
            XCTAssertEqual(narrowTitle.lowerBound, wideTitle.lowerBound, accuracy: pixel)
            XCTAssertEqual(width(narrowTitle), width(wideTitle), accuracy: pixel, "The title draws whole at \(scale)x.")
            XCTAssertGreaterThan(width(narrowTitle), 30)
            XCTAssertLessThan(narrowTitle.upperBound, field.lowerBound - 14)

            // The field's own fill: white at 6% over the pane's background.
            let fill = try XCTUnwrap(narrow.fieldFill)
            for (channel, base) in zip(fill, narrow.background) {
                XCTAssertEqual(Double(channel), Double(base) + 0.06 * Double(255 - base), accuracy: 4, "The field's fill at \(scale)x.")
            }
        }
    }
}
