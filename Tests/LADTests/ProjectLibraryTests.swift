import AppKit
import CryptoKit
import Darwin
import XCTest
@testable import LAD

/// A design's library keeps long-term documents with it, never programs or
/// scripts, and both the user and the agent arrange it.
/// Files dragged from Finder, as a drop destination sees them.
final class FinderDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("LAD-library-drop-\(UUID().uuidString)"))
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0

    let draggingSource: Any?

    init(_ urls: [URL]) {
        draggingSource = nil
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(urls as [NSURL])
    }

    /// Items dragged from a view of this app, such as the library's rows.
    init(_ writers: [NSPasteboardWriting], from source: NSView) {
        draggingSource = source
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(writers)
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

final class ProjectLibraryTests: XCTestCase {
    private static let pdf = Data("%PDF-1.7\n1 0 obj << >> endobj\n%%EOF\n".utf8)
    private static let machO = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]) + Data(repeating: 0, count: 64)

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url); ProjectPackage.clearSessionCache() }
        return url
    }

    // MARK: Policy

    func testOnlyListedDocumentFormatsAreAccepted() throws {
        for name in ["Datasheet.pdf", "Notes.md", "Process.TXT", "Tolerances.csv", "Spec.docx", "Budget.xlsx", "Review.pptx",
                     "Photo.jpeg", "Drawing.png", "Bracket.step", "Model.STL", "Flat pattern.dxf", "Machining.mov", "Memory.json"] {
            XCTAssertNoThrow(try ProjectLibraryPolicy.validateDocument(name: name, data: Self.pdf), name)
        }
        for name in ["install.sh", "build.py", "Run.command", "Helper.app", "Setup.pkg", "Image.dmg", "Profile.terminal",
                     "Automate.workflow", "Do it.shortcut", "Script.scpt", "Library.dylib", "Tool.jar", "Macro.docm",
                     "Sheet.xlsm", "Main.swift", "Program.c", "Setup.exe", "Link.webloc", "Device.mobileconfig"] {
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocument(name: name, data: Self.pdf), name) { error in
                XCTAssertTrue(error.localizedDescription.contains("can't hold programs or scripts"), "\(name): \(error.localizedDescription)")
            }
        }
        // Formats that can carry scripts or macros, archives and unknown
        // types are not documents the library holds.
        for name in ["Page.html", "Archive.zip", "Legacy.doc", "Settings.plist", "Notes", "Board.kicad_pcb",
                     "Plate.3mf", "Notes.text"] {
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocument(name: name, data: Self.pdf), name) { error in
                XCTAssertTrue(error.localizedDescription.contains("It holds documents such as"), "\(name): \(error.localizedDescription)")
            }
        }
        XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocument(name: "Empty.md", data: Data()))
    }

    func testProgramsAndScriptsAreRefusedByContentWhateverTheirName() {
        var windows = Data("MZ".utf8) + Data(repeating: 0, count: 0x3A)
        windows += Data([0x40, 0, 0, 0]) + Data("PE\0\0".utf8) + Data(repeating: 0, count: 16)
        let programs: [(Data, String)] = [
            (Self.machO, "a compiled program"),
            (Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]), "a compiled program"),
            (Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0]), "a compiled program"),
            (windows, "a compiled program"),
            (Data([0x00, 0x61, 0x73, 0x6D, 1, 0, 0, 0]), "a WebAssembly program"),
            (Data("!<arch>\nlibrary".utf8), "a compiled library"),
            (Data("#!/bin/sh\nrm -rf ~\n".utf8), "a script"),
            (Data([0xEF, 0xBB, 0xBF]) + Data("#!/bin/sh\n".utf8), "a script"),
            (Data("  \n#!/bin/sh\n".utf8), "a script")
        ]
        for (data, kind) in programs {
            XCTAssertEqual(ProjectLibraryPolicy.programContent(data), kind)
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocument(name: "Notes.txt", data: data)) { error in
                XCTAssertTrue(error.localizedDescription.contains(kind), error.localizedDescription)
            }
        }
        // Text that only starts like a Windows program, and code in a note.
        XCTAssertNil(ProjectLibraryPolicy.programContent(Data("MZ-80 restoration notes".utf8) + Data(repeating: 32, count: 80)))
        XCTAssertNil(ProjectLibraryPolicy.programContent(Data("# Wiring\n\n```sh\n#!/bin/sh\n```\n".utf8)))
    }

    func testAnSVGMustBeAPlainDrawing() {
        func svg(_ body: String, prolog: String = "") -> Data {
            Data((prolog + ##"<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="10" height="10">"##
                  + body + "</svg>").utf8)
        }
        let plain = [
            svg(##"<rect width="10" height="10" fill="#f80"/><a xlink:href="https://example.com/datasheet"><text>Spec</text></a>"##),
            // Illustrator's DTD and namespace entities.
            svg(##"<g><path d="M0 0L10 10"/></g>"##, prolog: ##"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd" [<!ENTITY ns_svg "http://www.w3.org/2000/svg">]>"##),
            // Diagram labels in XHTML, as drawing apps export them.
            svg(##"<foreignObject width="10" height="10"><div xmlns="http://www.w3.org/1999/xhtml">Label</div></foreignObject>"##)
        ]
        for data in plain {
            XCTAssertNil(ProjectLibrarySVG.activeContent(data), String(decoding: data, as: UTF8.self))
            XCTAssertNoThrow(try ProjectLibraryPolicy.validateDocument(name: "Diagram.svg", data: data))
        }
        let root = ##"<svg xmlns="http://www.w3.org/2000/svg""##
        let active: [(String, Data)] = [
            ("script", svg("<script>alert(1)</script>")),
            ("namespaced script", Data(##"<s:svg xmlns:s="http://www.w3.org/2000/svg"><s:script>alert(1)</s:script></s:svg>"##.utf8)),
            ("event handler", svg(##"<rect onclick="alert(1)"/>"##)),
            ("load handler", Data((root + ##" onload="alert(1)"/>"##).utf8)),
            ("script link with a tab", svg(##"<a xlink:href="java&#x09;script:alert(1)"><text>x</text></a>"##)),
            ("encoded script link", svg(##"<a href="&#106;avascript:alert(1)"><text>x</text></a>"##)),
            ("nested drawing", svg(##"<image href="data:image/svg+xml;base64,PHN2Zy8+"/>"##)),
            ("frame in a label", svg(##"<foreignObject><iframe xmlns="http://www.w3.org/1999/xhtml" src="https://example.com"/></foreignObject>"##)),
            ("handler in a label", svg(##"<foreignObject><img xmlns="http://www.w3.org/1999/xhtml" src="x" onerror="alert(1)"/></foreignObject>"##)),
            ("animated handler", svg(##"<set attributeName="onmouseover" to="alert(1)"/>"##)),
            ("animated link", svg(##"<a><animate attributeName="href" values="javascript:alert(1)"/><text>x</text></a>"##)),
            ("stylesheet", Data((##"<?xml-stylesheet type="text/xsl" href="evil.xsl"?>"## + root + "/>").utf8)),
            ("attribute default", Data((##"<!DOCTYPE svg [<!ATTLIST svg onload CDATA "alert(1)">]>"## + root + "/>").utf8)),
            ("entity with markup", Data((##"<!DOCTYPE svg [<!ENTITY x "<script>alert(1)</script>">]>"## + root + ">&x;</svg>").utf8)),
            ("external entity", Data((##"<!DOCTYPE svg [<!ENTITY x SYSTEM "file:///etc/hosts">]>"## + root + "><text>&x;</text></svg>").utf8)),
            ("parameter entity", Data((##"<!DOCTYPE svg [<!ENTITY % p SYSTEM "x.dtd"> %p;]>"## + root + "/>").utf8)),
            ("declaration behind a commented one", Data((##"<!-- <!DOCTYPE x> --><!DOCTYPE svg [<!ATTLIST svg onload CDATA "alert(1)">]>"## + root + "/>").utf8)),
            ("split script link", Data((##"<!DOCTYPE svg [<!ENTITY a "java"><!ENTITY b "script:">]>"## + root + ##"><a href="&a;&b;alert(1)"><text>x</text></a></svg>"##).utf8)),
            ("XHTML page", Data(##"<html xmlns="http://www.w3.org/1999/xhtml"><body>Hi</body></html>"##.utf8)),
            ("malformed", Data((root + "><rect>").utf8)),
            ("UTF-16", (root + "/>").data(using: .utf16)!)
        ]
        for (reason, data) in active {
            XCTAssertNotNil(ProjectLibrarySVG.activeContent(data), reason)
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocument(name: "Diagram.svg", data: data), reason)
        }
    }

    /// The check reads a drawing as UTF-8, so every other reader must too.
    func testAnSVGMustReadTheSameToEveryReader() {
        let root = ##"<svg xmlns="http://www.w3.org/2000/svg""##
        let drawing = root + "><text>12 mm</text></svg>", accented = root + "><text>Pièce ½</text></svg>"
        func declared(_ encoding: String) -> String { ##"<?xml version="1.0" encoding="\##(encoding)"?>"## }
        let padding = String(repeating: " ", count: 2_000)
        for text in [
            accented, declared("UTF-8") + accented, declared("utf-8") + "\n" + accented, "\u{FEFF}" + accented, "\u{FEFF}" + declared("UTF-8") + accented,
            "<?xml version='1.0' encoding='UTF-8' standalone='no'?>" + accented, ##"<?xml version="1.0" standalone="no"?>"## + accented,
            "<?xml version = \"1.0\"\n\tencoding = \"utf-8\" ?>\r\n" + accented, "<?xml version=\"1.0\"" + padding + "encoding=\"UTF-8\"?>" + accented,
            // ASCII text reads the same in each of these.
            declared("US-ASCII") + drawing, declared("iso-8859-1") + drawing, declared("Windows-1252") + drawing
        ] {
            XCTAssertNil(ProjectLibrarySVG.activeContent(Data(text.utf8)), text)
        }

        // A script that a reader of UTF-7 takes for a comment, and a browser runs.
        let hidden = root + ">+ADwAIQAtAC0-<script>alert(1)</script>+AC0ALQA+-</svg>"
        let external = ##"<!DOCTYPE svg [<!ENTITY x SYSTEM "file:///etc/hosts">]>"## + root + "><text>&x;</text></svg>"
        var refused: [(String, Data)] = [
            ("UTF-7 script", Data((declared("UTF-7") + hidden).utf8)),
            ("padded UTF-7 script", Data(("<?xml version=\"1.0\"" + padding + "encoding=\"UTF-7\"?>" + hidden).utf8)),
            ("Latin-1 text", (declared("ISO-8859-1") + accented).data(using: .isoLatin1)!),
            ("UTF-8 text declared as Latin-1", Data((declared("ISO-8859-1") + accented).utf8)),
            ("UTF-8 text declared as ASCII", Data((declared("US-ASCII") + accented).utf8)),
            ("byte order mark that disagrees", Data(("\u{FEFF}" + declared("ISO-8859-1") + drawing).utf8)),
            ("declaration that never ends", Data(("<?xml version=\"1.0\" encoding=\"UTF-7\">" + drawing).utf8)),
            ("null character", Data((drawing + "\0").utf8)),
            // Quotes and brackets that a combining mark joins to in Swift.
            ("external entity after a combining mark",
             Data((##"<!DOCTYPE svg SYSTEM "\##u{301}" [<!ENTITY x SYSTEM "file:///etc/hosts">]>"## + root + "><text>&x;</text></svg>").utf8))
        ]
        // Declarations that are misplaced or not XML's, which browsers may
        // read anyway, or whose encoding only some would find.
        for declaration in [
            declared("UTF-8") + declared("Shift_JIS"), "\n" + declared("Shift_JIS"), "<!-- x -->" + declared("Shift_JIS"),
            "\u{FEFF}\u{FEFF}" + declared("UTF-8"), declared("UTF-8") + "\u{FEFF}", ##"<?xml encoding="Shift_JIS"?>"##, ##"<?xml encoding="UTF-8"?>"##,
            ##"<?xml version="1.0 encoding='Shift_JIS'"?>"##, ##"<?xml version="1.0" standalone='encoding="Shift_JIS"'?>"##,
            ##"<?xml version="1.0" encoding="UTF-8" encoding="Shift_JIS"?>"##, ##"<?xml version="1.0" ENCODING="Shift_JIS"?>"##,
            ##"<?xml-x encoding="Shift_JIS"?>"##
        ] {
            refused.append((declaration, Data((declaration + drawing).utf8)))
        }
        for encoding in ["UTF7", "Shift_JIS", "GBK", "ISO-2022-JP", "UTF-16", "UCS-4", "IBM037", "x-user-defined"] {
            refused.append((encoding, Data((declared(encoding) + drawing).utf8)))
        }
        for (encoding, mark) in [(String.Encoding.utf16LittleEndian, [0xFF, 0xFE]), (.utf16BigEndian, [0xFE, 0xFF]),
                                 (.utf32LittleEndian, [0xFF, 0xFE, 0, 0]), (.utf32BigEndian, [0, 0, 0xFE, 0xFF])] as [(String.Encoding, [UInt8])] {
            for text in [drawing, ##"<?xml version="1.0"?>"## + external, "<?x?>" + external] {
                refused.append(("\(encoding) \(text)", text.data(using: encoding)!))
                refused.append(("marked \(encoding) \(text)", Data(mark) + text.data(using: encoding)!))
            }
        }
        for (reason, data) in refused { XCTAssertNotNil(ProjectLibrarySVG.activeContent(data), reason) }
    }

    func testACopysNameCannotInjectIntoAnAppThatPutsItsPathIntoCode() throws {
        XCTAssertEqual(ProjectLibraryPolicy.fileName(##"Bracket");echo("x");import("Bracket.stl"##),
                       "Bracket_)_echo(_x_)_import(_Bracket.stl")
        XCTAssertEqual(ProjectLibraryPolicy.fileName("-rf $HOME `x` 'q'.pdf"), "_-rf _HOME _x_ _q_.pdf")
        XCTAssertEqual(ProjectLibraryPolicy.fileName("Motor (rev B), v2+.pdf"), "Motor (rev B), v2+.pdf")
        XCTAssertEqual(ProjectLibraryPolicy.fileName("Données ½ 図面.PDF"), "Données ½ 図面.PDF")
        let copy = try ProjectLibraryOpening.stagedCopy(name: ##"a";b.pdf"##, data: Self.pdf, sha256: SHA256.hexDigest(Self.pdf))
        XCTAssertEqual(copy.lastPathComponent, "a__b.pdf")
    }

    func testAChangedCopyIsWrittenAgainBeforeOpening() throws {
        let data = Data("Bend radius 1 t\n".utf8)
        let copy = try ProjectLibraryOpening.stagedCopy(name: "Bending.md", data: data, sha256: SHA256.hexDigest(data))
        // Something rewrites the copy in place, keeping its size and mode.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)
        try Data("Bend radius 9 t\n".utf8).write(to: copy)
        removexattr(copy.path, "com.apple.quarantine", 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: copy.path)
        let again = try ProjectLibraryOpening.stagedCopy(name: "Bending.md", data: data, sha256: SHA256.hexDigest(data))
        XCTAssertEqual(again, copy)
        XCTAssertEqual(try Data(contentsOf: again), data)
        XCTAssertGreaterThan(getxattr(again.path, "com.apple.quarantine", nil, 0, 0, 0), 0)
    }

    func testNamesAreValidAndUniqueInAFolderRegardlessOfCase() throws {
        for name in ["", " Notes.md", "Notes.md ", ".hidden.md", "a/b.md", "a:b.md", "Line\nbreak.md"] {
            XCTAssertThrowsError(try ProjectLibraryPolicy.validateDocumentName(name), name)
        }
        var library = ProjectLibrary()
        let folder = try library.addFolder(named: "Datasheets", in: nil, by: .user)
        try library.addDocument(named: "Motor.pdf", data: Self.pdf, in: folder, by: .user)
        XCTAssertThrowsError(try library.addDocument(named: "MOTOR.pdf", data: Self.pdf, in: folder, by: .agent))
        XCTAssertThrowsError(try library.addFolder(named: "datasheets", in: nil, by: .agent))
        // The same name can be in another folder.
        XCTAssertNoThrow(try library.addDocument(named: "Motor.pdf", data: Self.pdf, in: nil, by: .agent))
        XCTAssertEqual(library.availableName("Motor.pdf", in: folder), "Motor 2.pdf")
        XCTAssertEqual(library.availableName("Datasheets", in: nil), "Datasheets 2")
    }

    // MARK: Editing

    func testEditingKeepsAValidTree() throws {
        var library = ProjectLibrary()
        let process = try library.folder(atPath: ["Process", "Sheet metal"], creatingFor: .agent)
        let notes = try library.addDocument(named: "Notes.md", data: Data("Bend radius 1 t".utf8), in: process, by: .agent)
        XCTAssertEqual(library.path(of: notes), "Process/Sheet metal/Notes.md")
        XCTAssertEqual(try library.item(atPath: "process/SHEET METAL/notes.md")?.id, notes)
        XCTAssertNil(try library.item(atPath: "Process/Sheet metal/Notes.md/More"), "A document has no contents.")

        // Replacing keeps the document's identity.
        XCTAssertThrowsError(try library.addDocument(named: "Notes.md", data: Self.pdf, in: process, by: .user))
        let replaced = try library.addDocument(named: "Notes.md", data: Data("Bend radius 2 t".utf8), in: process, by: .user, replacing: true)
        XCTAssertEqual(replaced, notes)
        XCTAssertEqual(library.item(notes)?.data, Data("Bend radius 2 t".utf8))
        XCTAssertEqual(library.item(notes)?.addedBy, .agent, "Who first added a document stays.")
        XCTAssertEqual(library.item(notes)?.sha256, SHA256.hexDigest(Data("Bend radius 2 t".utf8)))

        // Renaming checks the document's new name.
        XCTAssertThrowsError(try library.rename(notes, to: "Notes.sh"))
        try library.rename(notes, to: "notes.MD")
        XCTAssertEqual(library.path(of: notes), "Process/Sheet metal/notes.MD")

        // A folder moves with its contents, never into itself.
        let processID = try XCTUnwrap(try library.item(atPath: "Process")?.id)
        XCTAssertThrowsError(try library.move([processID], to: process))
        let archive = try library.addFolder(named: "Archive", in: nil, by: .user)
        try library.move([processID, notes], to: archive)
        XCTAssertEqual(library.path(of: notes), "Archive/Process/Sheet metal/notes.MD",
                       "An item inside a moved folder stays in it.")
        try library.move(notes, to: nil, named: "Bending.md")
        XCTAssertEqual(library.path(of: notes), "Bending.md")

        library.remove([archive])
        XCTAssertEqual(library.items.map(\.id), [notes], "Removing a folder removes everything in it.")
        XCTAssertNoThrow(try ProjectLibrary(validating: library.items))
    }

    func testDatesChangeAsFinderDatesFiles() throws {
        let times = (0...6).map { Date(timeIntervalSinceReferenceDate: Double($0) * 60) }
        var library = ProjectLibrary()
        let hardware = try library.addFolder(named: "Hardware", in: nil, by: .lad, at: times[0])
        let archive = try library.addFolder(named: "Archive", in: nil, by: .user, at: times[0])
        func date(_ id: UUID) -> Date? { library.item(id)?.modifiedAt }

        let insert = try library.addDocument(named: "Insert.pdf", data: Self.pdf, in: hardware, by: .user, at: times[1])
        XCTAssertEqual(date(hardware), times[1], "Adding to a folder changes it.")
        try library.addDocument(named: "Insert.pdf", data: Data("%PDF-1.7 revised".utf8), in: hardware, by: .agent,
                                at: times[2], replacing: true)
        XCTAssertEqual(date(insert), times[2], "Changing a document's contents changes its date.")
        XCTAssertEqual(library.item(insert)?.addedBy, .user, "Who first added it stays.")
        XCTAssertEqual(date(hardware), times[1], "Changing a document's contents leaves its folder.")

        try library.rename(insert, to: "M3 insert.pdf", at: times[3])
        XCTAssertEqual(date(insert), times[2], "Renaming leaves the document's date.")
        XCTAssertEqual(date(hardware), times[3], "Renaming changes its folder.")
        try library.move([insert], to: archive, at: times[4])
        XCTAssertEqual(date(insert), times[2], "Moving leaves the document's date.")
        XCTAssertEqual([date(hardware), date(archive)], [times[4], times[4]], "Both folders change.")
        try library.move([archive], to: nil, at: times[5])
        XCTAssertEqual(date(archive), times[4], "An item that stays where it is doesn't change.")
        library.remove([insert], at: times[6])
        XCTAssertEqual(date(archive), times[6], "Removing from a folder changes it.")
    }

    func testLookupsFollowEveryEdit() throws {
        var library = ProjectLibrary.initial()
        let hardware = try XCTUnwrap(try library.item(atPath: "Hardware")?.id)
        var documents = [UUID]()
        for number in 1...40 {
            documents.append(try library.addDocument(named: "Part \(number).md", data: Data("Part \(number)".utf8),
                                                     in: number.isMultiple(of: 2) ? hardware : nil, by: .user))
        }
        let fasteners = try library.folder(atPath: ["Hardware", "Fasteners"], creatingFor: .user)
        try library.move(Array(documents.prefix(10)), to: fasteners)
        try library.rename(documents[10], to: "Renamed.md")
        try library.addDocument(named: "part 12.md", data: Data("Replaced".utf8), in: hardware, by: .agent, replacing: true)
        library.remove([documents[20], documents[21]])
        let rebuilt = ProjectLibrary(validated: library.items)
        for item in library.items {
            XCTAssertEqual(library.child(named: item.name.uppercased(), in: item.parentID)?.id, item.id)
            XCTAssertEqual(library.item(item.id), item)
            XCTAssertEqual(library.children(of: item.parentID).map(\.id), rebuilt.children(of: item.parentID).map(\.id))
            XCTAssertEqual(library.path(of: item.id), rebuilt.path(of: item.id))
        }
        XCTAssertEqual(library.totalBytes, library.items.reduce(0) { $0 + $1.byteCount })
        XCTAssertEqual(library.documentCount, library.items.filter { !$0.isFolder }.count)
        XCTAssertEqual(library.totalBytes, rebuilt.totalBytes)
        XCTAssertNil(library.item(documents[20]))
        XCTAssertEqual(library.documentCount(inside: hardware), library.items.filter { !$0.isFolder && library.path(of: $0.id)!.hasPrefix("Hardware/") }.count)
    }

    func testOnlyAnotherExtensionChecksADocumentsContentsAgain() throws {
        // A document read as validated whose bytes start like a program.
        let item = ProjectLibraryItem(name: "Notes.txt", addedBy: .user, data: Self.machO, sha256: SHA256.hexDigest(Self.machO))
        var library = ProjectLibrary(validated: [item])
        XCTAssertNoThrow(try library.rename(item.id, to: "Other notes.TXT"), "The same extension checks only the name.")
        XCTAssertThrowsError(try library.rename(item.id, to: "Other notes.md"), "Another extension checks the bytes again.")
        // Saving and opening trust the contents checked when a document was added, and check its name.
        XCTAssertNoThrow(try ProjectLibrary(validating: [item]))
        var renamed = item
        renamed.name = "Notes.app"
        XCTAssertThrowsError(try ProjectLibrary(validating: [renamed]))
    }

    func testAFolderCantBeNamedLikeAnAppOrPackage() throws {
        var library = ProjectLibrary()
        for name in ["Helper.app", "Thing.workflow", "Other.lad", "Notes.rtfd", "Scripts.py"] {
            XCTAssertThrowsError(try library.addFolder(named: name, in: nil, by: .user), name)
        }
        let folder = try library.addFolder(named: "Datasheets v2.1", in: nil, by: .user)
        XCTAssertThrowsError(try library.rename(folder, to: "Datasheets.app"))
        XCTAssertThrowsError(try ProjectLibrary(validating: [ProjectLibraryItem(name: "Helper.app", addedBy: .user)]))
    }

    func testTheDesignsLimitBoundsAddedDocuments() throws {
        var library = ProjectLibrary()
        library.capacity = 64
        try library.addDocument(named: "Small.md", data: Data(repeating: 65, count: 40), in: nil, by: .user)
        XCTAssertThrowsError(try library.addDocument(named: "Large.md", data: Data(repeating: 65, count: 40), in: nil, by: .user)) { error in
            XCTAssertTrue(error.localizedDescription.contains("1,024 MB"), error.localizedDescription)
        }
        XCTAssertNoThrow(try library.addDocument(named: "Small.md", data: Data(repeating: 66, count: 60), in: nil, by: .user, replacing: true),
                         "Replacing frees the replaced bytes first.")
    }

    func testAResponseShowsDocumentsAddedBeforeItsRepair() throws {
        var library = ProjectLibrary()
        let memory = try library.addDocument(named: "Memory.md", data: Data("M".utf8), in: nil, by: .agent)
        let spec = try library.addDocument(named: "Spec.md", data: Data("S".utf8), in: nil, by: .agent)
        let folder = try library.addFolder(named: "Notes", in: nil, by: .agent)
        XCTAssertEqual(AppState.responseLibraryDocuments([memory, UUID()], then: [spec, memory, folder], in: library), [memory, spec])
    }

    func testOpeningADocumentTwiceAtOnceSharesOneCopy() async throws {
        for _ in 0..<10 {
            let data = Data("Concurrent \(UUID().uuidString)".utf8), sha256 = SHA256.hexDigest(data)
            let urls = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<12 { group.addTask { try ProjectLibraryOpening.stagedCopy(name: "Same.txt", data: data, sha256: sha256) } }
                var urls = [URL]()
                for try await url in group { urls.append(url) }
                return urls
            }
            XCTAssertEqual(Set(urls).count, 1)
            XCTAssertEqual(try Data(contentsOf: urls[0]), data)
        }
    }

    func testCompressedFormatsAreStoredAsTheyAre() throws {
        let url = try temporaryDirectory().appendingPathComponent("Design.lad", isDirectory: true)
        var library = ProjectLibrary()
        let scan = Data("%PDF-1.7\n".utf8) + Data(repeating: 65, count: 4_096)
        let notes = Data(repeating: 65, count: 4_096)
        try library.addDocument(named: "Scan.pdf", data: scan, in: nil, by: .user)
        try library.addDocument(named: "Notes.md", data: notes, in: nil, by: .user)
        try ProjectStore.write(project(library), to: url)
        var codecs = [String: String]()
        for file in try FileManager.default.contentsOfDirectory(at: url.appendingPathComponent("catalog"), includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix("assets-") {
            let bucket = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
            for (hash, descriptor) in bucket { codecs[hash] = descriptor["codec"] as? String }
        }
        XCTAssertEqual(codecs[SHA256.hexDigest(scan)], "raw", "A PDF is compressed already.")
        XCTAssertEqual(codecs[SHA256.hexDigest(notes)], "zlib")
    }

    @MainActor
    func testOnlyAddingADocumentStartsSavingANewProject() async throws {
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        try state.renameLibraryItem(try XCTUnwrap(try state.library.item(atPath: "Memory")?.id), to: "Notes")
        let drawings = try state.createLibraryFolder(named: "Drawings", in: nil)
        state.removeLibraryItems([drawings])
        XCTAssertFalse(state.canSaveProject, "Arranging the default folders doesn't start saving.")
        let file = root.appendingPathComponent("Spec.md")
        try Data("Spec".utf8).write(to: file)
        _ = await state.addLibraryFiles([file], to: nil)
        XCTAssertTrue(state.canSaveProject)
        await state.prepareToQuit()
    }

    @MainActor
    func testHidingThePaneEndsAQuestionOnIt() async throws {
        TestScreen.hold()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: try temporaryDirectory()), defaults: TestPreferences().defaults)
        state.newProject()
        let controller = ProjectLibraryPanelController()
        controller.toggle(state: state, owner: nil)
        let panel = try XCTUnwrap(controller.panel)
        let alert = NSAlert()
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Stop")
        var response: NSApplication.ModalResponse?
        alert.beginSheetModal(for: panel) { response = $0 }
        let deadline = ContinuousClock.now + .seconds(5)
        while panel.attachedSheet == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(panel.attachedSheet)
        controller.close()
        while response == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(response, .cancel, "Whatever waits on the question finishes.")
        await state.prepareToQuit()
    }

    func testFoldersNestOnlyToTheLimit() throws {
        var library = ProjectLibrary()
        let names = (1...ProjectLibrary.maximumDepth).map { "Level \($0)" }
        let deepest = try library.folder(atPath: names, creatingFor: .user)
        XCTAssertNoThrow(try library.addDocument(named: "Deep.md", data: Self.pdf, in: deepest, by: .user))
        XCTAssertThrowsError(try library.addFolder(named: "Too deep", in: deepest, by: .user))
        let other = try library.addFolder(named: "Other", in: nil, by: .user)
        XCTAssertThrowsError(try library.move([other], to: deepest))
    }

    func testValidatingRefusesWhatALibraryCannotHold() throws {
        let folder = ProjectLibraryItem(name: "Folder", addedBy: .user)
        func document(_ name: String, _ data: Data, in parent: UUID? = nil) -> ProjectLibraryItem {
            ProjectLibraryItem(parentID: parent, name: name, addedBy: .agent, data: data, sha256: SHA256.hexDigest(data))
        }
        XCTAssertNoThrow(try ProjectLibrary(validating: [folder, document("A.pdf", Self.pdf, in: folder.id)]))
        XCTAssertThrowsError(try ProjectLibrary(validating: [document("A.pdf", Self.pdf, in: UUID())]), "A missing folder")
        let file = document("A.pdf", Self.pdf)
        XCTAssertThrowsError(try ProjectLibrary(validating: [file, document("B.pdf", Self.pdf, in: file.id)]), "A document as a folder")
        var loop = ProjectLibraryItem(name: "Loop", addedBy: .user)
        loop.parentID = loop.id
        XCTAssertThrowsError(try ProjectLibrary(validating: [loop]), "A folder inside itself")
        XCTAssertThrowsError(try ProjectLibrary(validating: [folder, folder]), "Duplicate items")
        XCTAssertThrowsError(try ProjectLibrary(validating: [document("A.pdf", Self.pdf), document("a.PDF", Self.pdf)]))
        XCTAssertThrowsError(try ProjectLibrary(validating: [document("Run.command", Self.pdf)]))
        // A saved document's contents are trusted; opening it in an app checks them again.
        let program = document("Datasheet.pdf", Self.machO)
        XCTAssertNoThrow(try ProjectLibrary(validating: [program]))
        XCTAssertThrowsError(try ProjectLibraryOpening.stagedCopy(name: program.name, data: Self.machO, sha256: try XCTUnwrap(program.sha256)))
    }

    // MARK: Saving

    private func library() throws -> ProjectLibrary {
        var library = ProjectLibrary.initial()
        let datasheets = try library.addFolder(named: "Datasheets", in: nil, by: .user)
        try library.addDocument(named: "Motor.pdf", data: Self.pdf, in: datasheets, by: .user)
        try library.addDocument(named: "Memory.md", data: Data("The user prefers M3 hardware.\n".utf8), in: nil, by: .agent)
        try library.addFolder(named: "Empty", in: nil, by: .agent)
        return library
    }

    private func project(_ library: ProjectLibrary) -> LADProject {
        let revision = ProjectRevision(model: .bracket, parts: [PartNode(id: "body", name: "Body", solidIndices: [0])])
        return LADProject(messages: [ChatMessage(role: "user", content: "Create a bracket")], revisions: [revision],
                          selectedRevisionID: revision.id, projectID: UUID(), library: library.items)
    }

    func testTheLibrarySavesWithTheProjectAndGoesWithSaveNewWhenAsked() throws {
        let url = try temporaryDirectory().appendingPathComponent("Design.lad", isDirectory: true)
        let library = try library()
        var design = project(library)
        try ProjectStore.write(design, to: url)
        ProjectPackage.clearSessionCache()
        let restored = try ProjectStore.read(from: url)
        XCTAssertEqual(restored.library, library.items)
        XCTAssertEqual(restored.library?.compactMap(\.data), library.items.compactMap(\.data))
        XCTAssertEqual(try ProjectArchive.split(restored).metadata, try ProjectArchive.split(design).metadata)

        // Renaming and moving a document keeps its stored bytes.
        var edited = library
        let motor = try XCTUnwrap(try edited.item(atPath: "Datasheets/Motor.pdf")?.id)
        try edited.move(motor, to: nil, named: "Stepper motor.pdf")
        design.library = edited.items
        var metrics = ProjectPackage.WriteMetrics()
        try ProjectPackage.write(design, to: url, didFinish: { metrics = $0 })
        XCTAssertEqual(metrics.compressedAssets, 0)
        XCTAssertEqual(try ProjectStore.read(from: url).library, edited.items)

        // Removing the last copy of a document removes its asset.
        edited.remove([motor])
        design.library = edited.items
        try ProjectStore.write(design, to: url)
        let asset = url.appendingPathComponent("assets/sha256/\(SHA256.hexDigest(Self.pdf).prefix(2))/\(SHA256.hexDigest(Self.pdf))")
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.path))

        var copy = try SaveNewProject.snapshot(from: design)
        XCTAssertEqual(copy.library?.map(\.name), ProjectLibrary.initial().items.map(\.name),
                       "A new design starts with a new design's library.")
        SaveNewProject.copyLibrary(from: design, to: &copy)
        XCTAssertEqual(copy.library, edited.items)
    }

    func testOpenFoldersSaveWithTheDesign() throws {
        let url = try temporaryDirectory().appendingPathComponent("Design.lad", isDirectory: true)
        let library = try library()
        let datasheets = try XCTUnwrap(try library.item(atPath: "Datasheets")?.id)
        var design = project(library)
        design.libraryExpandedFolderIDs = [datasheets]
        try ProjectStore.write(design, to: url)
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).libraryExpandedFolderIDs, [datasheets])
        var copy = try SaveNewProject.snapshot(from: design)
        XCTAssertNil(copy.libraryExpandedFolderIDs)
        SaveNewProject.copyLibrary(from: design, to: &copy)
        XCTAssertEqual(copy.libraryExpandedFolderIDs, [datasheets])

        let motor = try XCTUnwrap(try library.item(atPath: "Datasheets/Motor.pdf")?.id)
        for invalid in [[motor], [UUID()], [datasheets, datasheets]] {
            design.libraryExpandedFolderIDs = invalid
            XCTAssertThrowsError(try ProjectStore.validate(design), "Only the library's folders open, each once.")
        }
    }

    func testOpeningRefusesAProjectWhoseLibraryHoldsAProgram() throws {
        let url = try temporaryDirectory().appendingPathComponent("Design.lad", isDirectory: true)
        try ProjectStore.write(project(try library()), to: url)
        ProjectPackage.clearSessionCache()
        // Someone renames a saved document so it would run when opened.
        let manifestURL = url.appendingPathComponent("project.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var items = try XCTUnwrap(manifest["library"] as? [[String: Any]])
        let index = try XCTUnwrap(items.firstIndex { $0["name"] as? String == "Memory.md" })
        items[index]["name"] = "Memory.command"
        manifest["library"] = items
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL)
        XCTAssertThrowsError(try ProjectStore.read(from: url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("can't hold programs or scripts"), error.localizedDescription)
        }
    }

    @MainActor
    func testANewProjectStartsWithTheDefaultFoldersWithoutSaving() async throws {
        let autosaves = try temporaryDirectory().appendingPathComponent("autosaves")
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: autosaves), defaults: TestPreferences().defaults)
        state.newProject()
        XCTAssertEqual(state.library.children(of: nil).map(\.name),
                       ["Components", "Hardware", "Manufacturing", "Materials", "Memory", "References", "Requirements"])
        XCTAssertTrue(state.library.items.allSatisfy { $0.isFolder && $0.addedBy == .lad }, "LAD added them.")
        XCTAssertFalse(state.canSaveProject, "The default folders alone don't start saving a new design.")
        await state.prepareToQuit()
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath: autosaves.path))?.isEmpty ?? true)

        // A design saved with them keeps who added them.
        let url = try temporaryDirectory().appendingPathComponent("Design.lad", isDirectory: true)
        try ProjectStore.write(project(ProjectLibrary.initial()), to: url)
        ProjectPackage.clearSessionCache()
        XCTAssertEqual(try ProjectStore.read(from: url).library?.map(\.addedBy),
                       Array(repeating: .lad, count: ProjectLibrary.defaultFolders.count))
    }

    // MARK: The user's files

    @MainActor
    func testAddingFilesKeepsTheirFoldersAndRefusesProgramsAndScripts() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("Datasheets", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: source.appendingPathComponent("Motors"), withIntermediateDirectories: true)
        try manager.createDirectory(at: source.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try manager.createDirectory(at: source.appendingPathComponent("Helper.app/Contents"), withIntermediateDirectories: true)
        try Self.pdf.write(to: source.appendingPathComponent("Controller.pdf"))
        try Data("Torque 0.4 Nm".utf8).write(to: source.appendingPathComponent("Motors/Stepper.md"))
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: source.appendingPathComponent("install.sh"))
        try Self.machO.write(to: source.appendingPathComponent("Manual.pdf"))
        try Data().write(to: source.appendingPathComponent(".DS_Store"))
        try manager.createSymbolicLink(at: source.appendingPathComponent("Shortcut.pdf"),
                                       withDestinationURL: source.appendingPathComponent("Controller.pdf"))
        let note = root.appendingPathComponent("Note.txt")
        try Data("Anodize black".utf8).write(to: note)

        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        let refusals = await state.addLibraryFiles([source, note], to: nil)
        let added = state.library.items.filter { $0.addedBy != .lad }
        XCTAssertEqual(Set(added.compactMap { state.library.path(of: $0.id) }),
                       ["Datasheets", "Datasheets/Controller.pdf", "Datasheets/Empty", "Datasheets/Motors",
                        "Datasheets/Motors/Stepper.md", "Note.txt"])
        XCTAssertTrue(added.allSatisfy { $0.addedBy == .user })
        XCTAssertEqual(refusals.count, 4, refusals.joined(separator: "\n"))
        XCTAssertTrue(refusals.contains { $0.contains("Helper.app") && $0.contains("programs or scripts") })
        XCTAssertTrue(refusals.contains { $0.contains("install.sh") && $0.contains("programs or scripts") })
        XCTAssertTrue(refusals.contains { $0.contains("Manual.pdf") && $0.contains("a compiled program") })
        XCTAssertTrue(refusals.contains { $0.contains("Shortcut.pdf") && $0.contains("alias or link") })

        // The same file again changes nothing; another with its name is kept beside it.
        let datasheets = try XCTUnwrap(try state.library.item(atPath: "Datasheets")?.id)
        let again = await state.addLibraryFiles([source.appendingPathComponent("Controller.pdf")], to: datasheets)
        XCTAssertTrue(again.isEmpty)
        XCTAssertEqual(state.library.children(of: datasheets).count, 3)
        try Data("%PDF-1.7 revised".utf8).write(to: root.appendingPathComponent("Controller.pdf"))
        _ = await state.addLibraryFiles([root.appendingPathComponent("Controller.pdf")], to: datasheets)
        XCTAssertEqual(Set(state.library.children(of: datasheets).map(\.name)), ["Controller.pdf", "Controller 2.pdf", "Empty", "Motors"])
        await state.prepareToQuit()
    }

    @MainActor
    func testADocumentOpensFromAReadOnlyCopyMarkedAsReceived() async throws {
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        let file = root.appendingPathComponent("Datasheet.pdf")
        try Self.pdf.write(to: file)
        _ = await state.addLibraryFiles([file], to: nil)
        var opened = [URL](), applications = [URL]()
        state.openLibraryFile = { opened.append($0); applications.append($1) }
        let id = try XCTUnwrap(try state.library.item(atPath: "Datasheet.pdf")?.id)
        try await state.openLibraryDocument(id)
        try await state.openLibraryDocument(id)
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(opened[0], opened[1], "Opening again shows the same copy.")
        let copy = try XCTUnwrap(opened.first)
        XCTAssertEqual(applications.first, NSWorkspace.shared.urlForApplication(toOpen: copy),
                       "The copy opens with the app macOS would open it with, which LAD checked.")
        XCTAssertEqual(copy.lastPathComponent, "Datasheet.pdf")
        XCTAssertTrue(copy.path.hasPrefix(ProjectLibraryOpening.root.path))
        XCTAssertEqual(try Data(contentsOf: copy), Self.pdf)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue, 0o444, "The copy is read-only and never executable.")
        XCTAssertGreaterThan(getxattr(copy.path, "com.apple.quarantine", nil, 0, 0, 0), 0, "The copy is marked as received.")

        state.openLibraryFile = { _, _ in throw LADError.message("The app couldn't open it.") }
        do {
            try await state.openLibraryDocument(id)
            XCTFail("A failed open is reported.")
        } catch { XCTAssertEqual(error.localizedDescription, "The app couldn't open it.") }
        await state.prepareToQuit()
    }

    /// An app bundle that declares the document types it opens.
    private func application(_ name: String, identifier: String, documentTypes: [[String: Any]]) throws -> URL {
        let url = try temporaryDirectory().appendingPathComponent("\(name).app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleName": name, "CFBundlePackageType": "APPL",
                                   "CFBundleDocumentTypes": documentTypes]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    @MainActor
    func testADocumentOpensOnlyWithAnAppThatViewsOrEditsIt() throws {
        let data = Data("Anodize black.\n".utf8)
        let copy = try ProjectLibraryOpening.stagedCopy(name: "Finish.txt", data: data, sha256: SHA256.hexDigest(data))
        func outcome(_ application: URL?) -> String {
            do { return try ProjectLibraryHandler.application(for: copy, named: "Finish.txt", resolve: { _ in application }).lastPathComponent }
            catch { return error.localizedDescription }
        }
        XCTAssertEqual(outcome(URL(fileURLWithPath: "/System/Applications/TextEdit.app")), "TextEdit.app")
        XCTAssertTrue(outcome(nil).contains("No app on this Mac opens “Finish.txt”. Choose one with Open With"), outcome(nil))
        for app in ["/System/Applications/Utilities/Terminal.app", "/System/Applications/Utilities/Script Editor.app",
                    "/System/Applications/Automator.app", "/System/Applications/Shortcuts.app",
                    "/System/Library/CoreServices/Installer.app"] {
            XCTAssertTrue(outcome(URL(fileURLWithPath: app)).contains("can run or install"), app)
        }
        // An app that declares itself the shell for a document runs it.
        let shell = try application("Runner", identifier: "test.lad.runner", documentTypes: [
            ["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.plain-text"]]])
        XCTAssertTrue(outcome(shell).contains("runs this kind of file"))
        // Claiming any file does not list a kind of document.
        let anything = try application("Anything", identifier: "test.lad.anything", documentTypes: [
            ["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.data"]],
            ["CFBundleTypeRole": "Viewer", "CFBundleTypeExtensions": ["*"]]])
        XCTAssertTrue(outcome(anything).contains("doesn't list it as a document it opens"))
        let viewer = try application("Notes Viewer", identifier: "test.lad.viewer", documentTypes: [
            ["CFBundleTypeRole": "Viewer", "CFBundleTypeExtensions": ["TXT"]]])
        XCTAssertEqual(outcome(viewer), "Notes Viewer.app")
    }

    @MainActor
    func testOnlyAFileMacOSSeesAsItsDocumentTypeOpens() throws {
        let root = try temporaryDirectory()
        let executable = root.appendingPathComponent("Notes.txt")
        try Data("Notes\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let folder = root.appendingPathComponent("Folder.txt", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        for url in [executable, folder] {
            XCTAssertThrowsError(try ProjectLibraryHandler.application(for: url, named: url.lastPathComponent, resolve: { _ in textEdit })) { error in
                XCTAssertTrue(error.localizedDescription.contains("doesn't see it as a document"), error.localizedDescription)
            }
        }
    }

    @MainActor
    func testMessagesNameTheDocumentAsTheLibraryDoes() throws {
        let data = Data("Bend radius 1 t\n".utf8)
        let copy = try ProjectLibraryOpening.stagedCopy(name: "Driver's mount.txt", data: data, sha256: SHA256.hexDigest(data))
        XCTAssertEqual(copy.lastPathComponent, "Driver_s mount.txt")
        XCTAssertThrowsError(try ProjectLibraryHandler.application(for: copy, named: "Driver's mount.txt", resolve: { _ in nil })) { error in
            XCTAssertTrue(error.localizedDescription.contains("“Driver's mount.txt”"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("Get Info in Finder"), error.localizedDescription)
        }
    }

    @MainActor
    func testOpenWithListsOnlyAppsLADMayOpenTheDocumentWith() async throws {
        let choice = ProjectLibraryHandler.applications(forDocumentsNamed: ["Notes.txt"])
        let identifiers = choice.applications.compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() }
        XCTAssertTrue(identifiers.contains("com.apple.textedit"), "\(identifiers)")
        XCTAssertFalse(identifiers.contains("com.apple.scripteditor2"), "Script Editor claims text files but runs scripts.")
        XCTAssertEqual(Set(identifiers).count, identifiers.count, "Each app appears once.")
        if let preferred = choice.defaultApplication { XCTAssertEqual(choice.applications.first, preferred) }

        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        let file = root.appendingPathComponent("Notes.txt")
        try Data("Anodize black.\n".utf8).write(to: file)
        _ = await state.addLibraryFiles([file], to: nil)
        let id = try XCTUnwrap(try state.library.item(atPath: "Notes.txt")?.id)
        var applications = [URL]()
        state.openLibraryFile = { _, application in applications.append(application) }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        try await state.openLibraryDocument(id, with: textEdit)
        XCTAssertEqual(applications, [textEdit])
        do {
            try await state.openLibraryDocument(id, with: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
            XCTFail("A chosen app is checked like the default.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("can run or install"), error.localizedDescription) }
        XCTAssertEqual(applications, [textEdit])
        await state.prepareToQuit()
    }

    @MainActor
    func testDraggingOutWritesACopyAndKeepsTheItem() async throws {
        TestScreen.hold()
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        var library = state.library
        let folder = try library.folder(atPath: ["Datasheets", "Motors"], creatingFor: .user)
        try library.addDocument(named: "Driver's spec.pdf", data: Self.pdf, in: folder, by: .user)
        try library.addDocument(named: #"Driver"s spec.pdf"#, data: Data("%PDF-1.7 other".utf8), in: folder, by: .user)
        try state.libraryConnection().update(library)
        let datasheets = try XCTUnwrap(try state.library.item(atPath: "Datasheets")?.id)

        let controller = ProjectLibraryPanelController()
        controller.toggle(state: state, owner: nil)
        defer { controller.close() }
        let panel = try XCTUnwrap(controller.panel)
        var outline: ProjectLibraryOutlineView?
        let deadline = ContinuousClock.now + .seconds(5)
        while outline == nil, ContinuousClock.now < deadline {
            panel.contentView?.layoutSubtreeIfNeeded()
            outline = Self.outline(in: panel.contentView)
            try await Task.sleep(for: .milliseconds(20))
        }
        let view = try XCTUnwrap(outline)
        let coordinator = try XCTUnwrap(view.dataSource as? ProjectLibraryOutline.Coordinator)
        while Self.row(of: datasheets, in: view) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let node = try XCTUnwrap(view.item(atRow: try XCTUnwrap(Self.row(of: datasheets, in: view))) as? ProjectLibraryOutline.Coordinator.Node)
        let promise = try XCTUnwrap(coordinator.outlineView(view, pasteboardWriterForItem: node) as? ProjectLibraryFilePromise)

        // Finder asks for the file name, then the folder's copy where it was dropped.
        let destination = root.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let name = promise.filePromiseProvider(promise, fileNameForType: promise.fileType)
        XCTAssertEqual(name, "Datasheets")
        let written = expectation(description: "written")
        var failure: Error?
        promise.filePromiseProvider(promise, writePromiseTo: destination.appendingPathComponent(name)) { failure = $0; written.fulfill() }
        await fulfillment(of: [written], timeout: 5)
        XCTAssertNil(failure)
        let motors = destination.appendingPathComponent("Datasheets/Motors")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: motors.path)),
                       ["Driver_s spec.pdf", "Driver_s spec 2.pdf"], "Copies get safe file names, kept apart.")
        let copy = motors.appendingPathComponent("Driver_s spec.pdf")
        XCTAssertTrue([Self.pdf, Data("%PDF-1.7 other".utf8)].contains(try Data(contentsOf: copy)))
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue, 0o644, "A dragged copy is the user's to edit, and never executable.")
        XCTAssertGreaterThan(getxattr(copy.path, "com.apple.quarantine", nil, 0, 0, 0), 0, "It is marked as received.")
        XCTAssertNotNil(try state.library.item(atPath: "Datasheets/Motors/Driver's spec.pdf"), "The library keeps what was dragged out.")

        // A second drop at the same place replaces nothing.
        let again = expectation(description: "refused")
        promise.filePromiseProvider(promise, writePromiseTo: destination.appendingPathComponent(name)) { failure = $0; again.fulfill() }
        await fulfillment(of: [again], timeout: 5)
        XCTAssertNotNil(failure)

        // Within the pane, the same drag still moves the item.
        let otherFolder = try state.createLibraryFolder(named: "Archive", in: nil)
        func archiveRow() -> ProjectLibraryOutline.Coordinator.Node? {
            (0..<view.numberOfRows).lazy.compactMap { view.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node }
                .first { $0.id == otherFolder }
        }
        while archiveRow() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let move = FinderDrag([promise], from: view)
        defer { move.draggingPasteboard.releaseGlobally() }
        let archive = try XCTUnwrap(archiveRow())
        XCTAssertEqual(coordinator.outlineView(view, validateDrop: move, proposedItem: archive, proposedChildIndex: NSOutlineViewDropOnItemIndex), .move)
        XCTAssertTrue(coordinator.outlineView(view, acceptDrop: move, item: archive, childIndex: NSOutlineViewDropOnItemIndex))
        XCTAssertNotNil(try state.library.item(atPath: "Archive/Datasheets/Motors/Driver's spec.pdf"))
        await state.prepareToQuit()
    }

    func testAProgramIsNeverStagedForOpening() {
        XCTAssertThrowsError(try ProjectLibraryOpening.stagedCopy(name: "Datasheet.pdf", data: Self.machO,
                                                                 sha256: SHA256.hexDigest(Self.machO)))
        XCTAssertThrowsError(try ProjectLibraryOpening.stagedCopy(name: "Run.command", data: Self.pdf,
                                                                 sha256: SHA256.hexDigest(Self.pdf)))
        XCTAssertThrowsError(try ProjectLibraryOpening.stagedCopy(name: "Datasheet.pdf", data: Self.pdf, sha256: "../escape"))
    }

    // MARK: The pane

    @MainActor
    func testThePaneListsTheLibraryAndOpensTheSelectedDocument() async throws {
        TestScreen.hold()
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        let folder = root.appendingPathComponent("Datasheets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.pdf.write(to: folder.appendingPathComponent("Motor.pdf"))
        try Data("Notes".utf8).write(to: root.appendingPathComponent("Notes.md"))
        _ = await state.addLibraryFiles([folder, root.appendingPathComponent("Notes.md")], to: nil)
        var opened = [URL]()
        state.openLibraryFile = { file, _ in opened.append(file) }

        let controller = ProjectLibraryPanelController()
        controller.toggle(state: state, owner: nil)
        defer { controller.close() }
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertEqual(panel.title, "Library")
        var outline: ProjectLibraryOutlineView?
        let deadline = ContinuousClock.now + .seconds(5)
        while outline == nil, ContinuousClock.now < deadline {
            panel.contentView?.layoutSubtreeIfNeeded()
            outline = Self.outline(in: panel.contentView)
            try await Task.sleep(for: .milliseconds(20))
        }
        let view = try XCTUnwrap(outline)
        let defaults = ProjectLibrary.defaultFolders.count
        XCTAssertEqual(view.numberOfRows, defaults + 2, "The top level lists the default folders, the added folder and the note.")
        XCTAssertTrue(view.tableColumns.allSatisfy { $0.sortDescriptorPrototype == nil }, "Columns don't reorder the library.")
        // Each level lists its folders and documents together in name order.
        for name in ["part 2.md", "Part 10.md", "alpha.md"] {
            try Data("Notes".utf8).write(to: root.appendingPathComponent(name))
        }
        _ = await state.addLibraryFiles(["part 2.md", "Part 10.md", "alpha.md"].map { root.appendingPathComponent($0) }, to: nil)
        func topLevel() -> [String] {
            (0..<view.numberOfRows).compactMap { row in
                guard view.level(forRow: row) == 0, let node = view.item(atRow: row) as? ProjectLibraryOutline.Coordinator.Node else { return nil }
                return state.library.item(node.id)?.name
            }
        }
        while topLevel().count < defaults + 5, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let names = topLevel()
        XCTAssertEqual(names, ["alpha.md", "Components", "Datasheets", "Hardware", "Manufacturing", "Materials", "Memory",
                               "Notes.md", "part 2.md", "Part 10.md", "References", "Requirements"])
        for added in ["alpha.md", "part 2.md", "Part 10.md"] {
            state.removeLibraryItems([try XCTUnwrap(try state.library.item(atPath: added)?.id)])
        }
        while (0..<view.numberOfRows).filter({ view.level(forRow: $0) == 0 }).count > defaults + 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let folderRow = try XCTUnwrap(Self.row(of: try XCTUnwrap(try state.library.item(atPath: "Datasheets")?.id), in: view))
        view.expandItem(view.item(atRow: folderRow))
        XCTAssertEqual(view.numberOfRows, defaults + 3)
        view.selectRowIndexes([folderRow + 1], byExtendingSelection: false)
        func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
        }
        panel.makeFirstResponder(view)
        XCTAssertFalse(view.performKeyEquivalent(with: try key("o", .command, code: 31)), "Command-O stays the app's Open Design.")
        view.keyDown(with: try key("\r", code: 36))
        while opened.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opened.map(\.lastPathComponent), ["Motor.pdf"], "Return opens the highlighted document.")
        // Command-Down Arrow reaches the outline before any menu.
        XCTAssertTrue(view.performKeyEquivalent(with: try key(String(UnicodeScalar(NSDownArrowFunctionKey)!), .command, code: 125)))
        while opened.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(opened.count, 2)
        opened = []

        // The pane follows library changes, keeping the folder open.
        let motor = try XCTUnwrap(try state.library.item(atPath: "Datasheets/Motor.pdf")?.id)
        try state.renameLibraryItem(motor, to: "Stepper.pdf")
        while (view.item(atRow: folderRow + 1) as? ProjectLibraryOutline.Coordinator.Node).flatMap({ state.library.item($0.id)?.name }) != "Stepper.pdf",
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(view.numberOfRows, defaults + 3)

        // A response's document button reveals it, opening its folder.
        view.collapseItem(view.item(atRow: folderRow))
        view.deselectAll(nil)
        controller.hide()
        controller.reveal(motor, state: state, owner: nil)
        XCTAssertTrue(controller.isVisible)
        var revealed: [UUID] = []
        while revealed != [motor], ContinuousClock.now < deadline {
            panel.contentView?.layoutSubtreeIfNeeded()
            let shown = Self.outline(in: panel.contentView)
            revealed = shown.map { outline in
                outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node)?.id }
            } ?? []
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(revealed, [motor])
        await state.prepareToQuit()
    }

    @MainActor
    func testThePaneKeepsFoldersOpenAsTheUserLeftThem() async throws {
        TestScreen.hold()
        let root = try temporaryDirectory()
        let store = ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves"))
        let state = AppState(autosaveStore: store, defaults: TestPreferences().defaults)
        state.newProject()
        var library = state.library
        let motors = try XCTUnwrap(try library.folder(atPath: ["Datasheets", "Motors"], creatingFor: .user))
        try library.addDocument(named: "Driver.pdf", data: Self.pdf, in: motors, by: .user)
        try state.libraryConnection().update(library)
        let datasheets = try XCTUnwrap(try state.library.item(atPath: "Datasheets")?.id)
        let driver = try XCTUnwrap(try state.library.item(atPath: "Datasheets/Motors/Driver.pdf")?.id)

        let controller = ProjectLibraryPanelController()
        defer { controller.close() }
        let deadline = ContinuousClock.now + .seconds(5)
        func shown(_ state: AppState) async throws -> ProjectLibraryOutlineView {
            controller.show(state: state, owner: nil)
            var outline: ProjectLibraryOutlineView?
            while outline.map({ Self.row(of: datasheets, in: $0) == nil }) ?? true, ContinuousClock.now < deadline {
                controller.panel?.contentView?.layoutSubtreeIfNeeded()
                outline = Self.outline(in: controller.panel?.contentView)
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(outline)
        }
        func item(_ id: UUID, in view: NSOutlineView) throws -> Any {
            try XCTUnwrap(view.item(atRow: try XCTUnwrap(Self.row(of: id, in: view))))
        }

        var view = try await shown(state)
        XCTAssertNil(Self.row(of: motors, in: view))
        view.expandItem(try item(datasheets, in: view))
        view.expandItem(try item(motors, in: view))
        XCTAssertEqual(state.libraryExpandedFolderIDs, [datasheets, motors])
        // Option closes the folders inside too.
        view.collapseItem(try item(datasheets, in: view), collapseChildren: true)
        XCTAssertEqual(state.libraryExpandedFolderIDs, [])
        view.expandItem(try item(datasheets, in: view))
        XCTAssertNil(Self.row(of: driver, in: view))
        view.expandItem(try item(motors, in: view))
        // A folder inside a closed folder stays open for when it opens again.
        view.collapseItem(try item(datasheets, in: view))
        XCTAssertEqual(state.libraryExpandedFolderIDs, [motors])
        controller.hide()
        view = try await shown(state)
        XCTAssertNil(Self.row(of: motors, in: view))
        view.expandItem(try item(datasheets, in: view))
        XCTAssertEqual(Self.row(of: driver, in: view), try XCTUnwrap(Self.row(of: datasheets, in: view)) + 2)
        controller.hide()
        view = try await shown(state)
        XCTAssertEqual(Self.row(of: driver, in: view), try XCTUnwrap(Self.row(of: datasheets, in: view)) + 2)
        controller.hide()

        // Reopening the design opens the same folders.
        await state.prepareToQuit()
        let url = try XCTUnwrap(state.projectURL)
        let saved = try ProjectStore.read(from: url)
        XCTAssertEqual(saved.libraryExpandedFolderIDs, [datasheets, motors])
        let reopened = AppState(autosaveStore: store, defaults: TestPreferences().defaults)
        reopened.loadProject(saved, from: url)
        view = try await shown(reopened)
        XCTAssertEqual(Self.row(of: driver, in: view), try XCTUnwrap(Self.row(of: datasheets, in: view)) + 2)

        // A deleted folder is forgotten.
        reopened.removeLibraryItems([motors])
        XCTAssertEqual(reopened.libraryExpandedFolderIDs, [datasheets])
        await reopened.prepareToQuit()
    }

    func testOnlyAResponseShowsLibraryDocuments() throws {
        let response = ChatMessage(role: "assistant", content: "Noted.", phase: "response", libraryDocumentIDs: [UUID()])
        XCTAssertNoThrow(try ProjectStore.validate(LADProject(messages: [response], revisions: [], selectedRevisionID: nil)))
        for message in [ChatMessage(role: "user", content: "Hi", libraryDocumentIDs: [UUID()]),
                        ChatMessage(role: "assistant", content: "Working", phase: "commentary", libraryDocumentIDs: [UUID()]),
                        ChatMessage(role: "assistant", content: "Noted.", phase: "response", libraryDocumentIDs: [])] {
            XCTAssertThrowsError(try ProjectStore.validate(LADProject(messages: [message], revisions: [], selectedRevisionID: nil)))
        }
    }

    @MainActor
    func testFilesAndFoldersDroppedFromFinderAreAdded() async throws {
        TestScreen.hold()
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        // An empty library shows its placeholder.
        state.removeLibraryItems(Set(state.library.items.map(\.id)))
        let source = root.appendingPathComponent("Drawings", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>"#.utf8)
        try svg.write(to: source.appendingPathComponent("Flat pattern.svg"))
        try Self.pdf.write(to: root.appendingPathComponent("Datasheet.pdf"))
        try Data("#!/bin/sh\n".utf8).write(to: root.appendingPathComponent("install.sh"))

        let controller = ProjectLibraryPanelController()
        controller.toggle(state: state, owner: nil)
        defer { controller.close() }
        let panel = try XCTUnwrap(controller.panel)
        var outline: ProjectLibraryOutlineView?
        let deadline = ContinuousClock.now + .seconds(5)
        while outline == nil, ContinuousClock.now < deadline {
            panel.contentView?.layoutSubtreeIfNeeded()
            outline = Self.outline(in: panel.contentView)
            try await Task.sleep(for: .milliseconds(20))
        }
        let view = try XCTUnwrap(outline)
        let coordinator = try XCTUnwrap(view.dataSource as? ProjectLibraryOutline.Coordinator)
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
        // The empty library's placeholder lets drops through to the outline.
        let content = try XCTUnwrap(panel.contentView)
        let hit = try XCTUnwrap(content.hitTest(NSPoint(x: content.bounds.midX, y: content.bounds.midY)))
        XCTAssertTrue(hit.isDescendant(of: try XCTUnwrap(view.enclosingScrollView)), "\(hit)")

        let drop = FinderDrag([source, root.appendingPathComponent("Datasheet.pdf"), root.appendingPathComponent("install.sh")])
        defer { drop.draggingPasteboard.releaseGlobally() }
        XCTAssertEqual(coordinator.outlineView(view, validateDrop: drop, proposedItem: nil, proposedChildIndex: 0), .copy)
        XCTAssertTrue(coordinator.outlineView(view, acceptDrop: drop, item: nil, childIndex: NSOutlineViewDropOnItemIndex))
        while state.library.documentCount < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(Set(state.library.items.compactMap { state.library.path(of: $0.id) }),
                       ["Drawings", "Drawings/Flat pattern.svg", "Datasheet.pdf"])
        XCTAssertEqual(try state.library.item(atPath: "Drawings/Flat pattern.svg")?.data, svg)

        // A drop on a folder adds into it.
        try Self.pdf.write(to: root.appendingPathComponent("Bend table.pdf"))
        let drawings = try XCTUnwrap(try state.library.item(atPath: "Drawings")?.id)
        while view.numberOfRows < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let folder = try XCTUnwrap((0..<view.numberOfRows).lazy.compactMap { view.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node }
            .first { $0.id == drawings })
        let second = FinderDrag([root.appendingPathComponent("Bend table.pdf")])
        defer { second.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(coordinator.outlineView(view, acceptDrop: second, item: folder, childIndex: NSOutlineViewDropOnItemIndex))
        while state.library.documentCount < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(try state.library.item(atPath: "Drawings/Bend table.pdf"))
        // Wait for the refusal alert, then dismiss it.
        while panel.attachedSheet == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if let sheet = panel.attachedSheet { panel.endSheet(sheet) }
        while panel.attachedSheet != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }

        // Dropping a different document of the same name asks, as Finder does.
        let revised = root.appendingPathComponent("Revised", isDirectory: true)
        try FileManager.default.createDirectory(at: revised, withIntermediateDirectories: true)
        try Data("%PDF-1.7 revised".utf8).write(to: revised.appendingPathComponent("Datasheet.pdf"))
        let third = FinderDrag([revised.appendingPathComponent("Datasheet.pdf")])
        defer { third.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(coordinator.outlineView(view, acceptDrop: third, item: nil, childIndex: NSOutlineViewDropOnItemIndex))
        let question = ContinuousClock.now + .seconds(5)
        while panel.attachedSheet == nil, ContinuousClock.now < question { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try XCTUnwrap(panel.attachedSheet)
        let buttons = Self.buttons(in: sheet.contentView)
        XCTAssertEqual(Set(buttons.map(\.title)).intersection(["Replace", "Stop", "Keep Both"]), ["Replace", "Stop", "Keep Both"])
        XCTAssertFalse(buttons.contains { $0.title == "Apply to All" && !$0.isHidden }, "One question has nothing to apply to.")
        try XCTUnwrap(buttons.first { $0.title == "Replace" }).performClick(nil)
        let replaced = ContinuousClock.now + .seconds(5)
        while try state.library.item(atPath: "Datasheet.pdf")?.data != Data("%PDF-1.7 revised".utf8), ContinuousClock.now < replaced {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try state.library.item(atPath: "Datasheet.pdf")?.data, Data("%PDF-1.7 revised".utf8))
        XCTAssertNil(try state.library.item(atPath: "Datasheet 2.pdf"))
        await state.prepareToQuit()
    }

    private static func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        let own = (view as? NSButton).map { [$0] } ?? []
        return own + view.subviews.flatMap { buttons(in: $0) }
    }

    @MainActor
    func testAddingADocumentWithATakenNameAsksAsFinderDoes() async throws {
        let root = try temporaryDirectory()
        let state = AppState(autosaveStore: ProjectAutosaveStore(rootDirectory: root.appendingPathComponent("autosaves")), defaults: TestPreferences().defaults)
        state.newProject()
        var library = state.library
        let hardware = try XCTUnwrap(try library.item(atPath: "Hardware")?.id)
        let earlier = Date(timeIntervalSinceReferenceDate: 0)
        let insert = try library.addDocument(named: "Insert.pdf", data: Self.pdf, in: hardware, by: .agent, at: earlier)
        try state.libraryConnection().update(library)
        let incoming = root.appendingPathComponent("Incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let revised = Data("%PDF-1.7 revised".utf8), nut = Data("%PDF-1.7 nut".utf8)
        try revised.write(to: incoming.appendingPathComponent("Insert.pdf"))
        try nut.write(to: incoming.appendingPathComponent("Nut.pdf"))
        let files = [incoming.appendingPathComponent("Insert.pdf"), incoming.appendingPathComponent("Nut.pdf")]
        var asked = [String]()
        func answering(_ choice: AppState.LibraryNameConflictChoice, all: Bool = false)
            -> @MainActor (String, Int) async -> (choice: AppState.LibraryNameConflictChoice, applyToAll: Bool) {
            { name, remaining in asked.append("\(name) \(remaining)"); return (choice, all) }
        }

        let script = incoming.appendingPathComponent("install.sh")
        try Data("echo\n".utf8).write(to: script)
        var refusals = await state.addLibraryFiles(files + [script], to: hardware, resolve: answering(.stop))
        XCTAssertEqual(asked, ["Insert.pdf 1"])
        XCTAssertEqual(refusals.count, 1, "Stop still says what was refused.")
        XCTAssertTrue(refusals.first?.contains("install.sh") == true)
        XCTAssertNil(try state.library.item(atPath: "Hardware/Nut.pdf"), "Stop adds nothing.")
        XCTAssertEqual(state.library.item(insert)?.data, Self.pdf)

        asked = []
        refusals = await state.addLibraryFiles(files, to: hardware, resolve: answering(.keepBoth))
        XCTAssertEqual(asked, ["Insert.pdf 1"])
        XCTAssertEqual(try state.library.item(atPath: "Hardware/Insert 2.pdf")?.data, revised, "Keep Both numbers the added one.")
        XCTAssertEqual(try state.library.item(atPath: "Hardware/Nut.pdf")?.data, nut)

        asked = []
        refusals = await state.addLibraryFiles([files[1]], to: hardware, resolve: answering(.replace))
        XCTAssertEqual(asked, [], "The same document again is left alone without asking.")

        refusals = await state.addLibraryFiles([files[0]], to: hardware, resolve: answering(.replace))
        XCTAssertEqual(asked, ["Insert.pdf 1"])
        let replaced = try XCTUnwrap(state.library.item(insert))
        XCTAssertEqual(replaced.data, revised, "Replace keeps the document's place in the library.")
        XCTAssertEqual(replaced.addedBy, .agent, "Who first added it stays.")
        XCTAssertGreaterThan(replaced.modifiedAt, earlier, "Its date is the change's.")

        // Apply to All answers the rest.
        try Data("%PDF-1.7 third".utf8).write(to: files[0])
        try Data("%PDF-1.7 other nut".utf8).write(to: files[1])
        asked = []
        refusals = await state.addLibraryFiles(files, to: hardware, resolve: answering(.keepBoth, all: true))
        XCTAssertEqual(asked, ["Insert.pdf 2"])
        XCTAssertNotNil(try state.library.item(atPath: "Hardware/Insert 3.pdf"))
        XCTAssertNotNil(try state.library.item(atPath: "Hardware/Nut 2.pdf"))
        XCTAssertTrue(refusals.isEmpty)
        await state.prepareToQuit()
    }

    private static func row(of id: UUID, in view: NSOutlineView) -> Int? {
        (0..<view.numberOfRows).first { (view.item(atRow: $0) as? ProjectLibraryOutline.Coordinator.Node)?.id == id }
    }

    private static func outline(in view: NSView?) -> ProjectLibraryOutlineView? {
        guard let view else { return nil }
        if let outline = view as? ProjectLibraryOutlineView { return outline }
        for subview in view.subviews { if let outline = outline(in: subview) { return outline } }
        return nil
    }
}
