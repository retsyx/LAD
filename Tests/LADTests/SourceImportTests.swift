import CryptoKit
import Darwin
import UniformTypeIdentifiers
import XCTest
@testable import LAD

final class SourceImportTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-source-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testExtractsFileURLsTildeAndDeduplicatesWithoutReading() {
        let prompt = "Import file:///tmp/My%20Part.fs and \"/tmp/My Part.fs\"; also ~/Designs/case.fs. Keep \"/tmp/My Part.fs\"'s holes."
        let references = SourceImport.references(in: prompt)
        XCTAssertEqual(references.map(\.text), ["file:///tmp/My%20Part.fs", "/tmp/My Part.fs", "~/Designs/case.fs"])
        XCTAssertEqual(references.map(\.url.path), ["/tmp/My Part.fs", "/tmp/My Part.fs",
                                                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Designs/case.fs").path])
        XCTAssertTrue(SourceImport.references(in: "https://example.com/design.fs onshape/std/common.fs /tmp/design.fsx").isEmpty)
        XCTAssertTrue(SourceImport.references(in: "https://example.com/-/part.fs").isEmpty)
    }

    /// `D` stands for a folder with the files below.
    func testFindsTheFilesARequestNamesAmongOtherSlashes() throws {
        let directory = try temporaryDirectory()
        for path in ["part.py", "loads.json", "My Parts/old bracket.py", "My Parts/v2.json files/rib.scad", "notes.py.txt", "lib.py/gear.py", "部品/板.json"] {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("width = 23\n".utf8).write(to: file)
        }
        let requests: [(String, [String])] = [
            // Slashes of measurements, choices, dates and units.
            ("Hold +/- 0.2 mm and import D/loads.json", ["D/loads.json"]),
            ("Hold +/-0.2 mm (45°/90°, 1/4\" / 6 mm) as in D/loads.json", ["D/loads.json"]),
            ("Use M3 / M4 screws and 3/8 or 1 /2 in holes with D/part.py", ["D/part.py"]),
            ("On 12/24/2026 or 24 / 12, cut and/or drill at 5 mm/s or N / mm^2 per D/loads.json", ["D/loads.json"]),
            ("Use M3 / M4 screws, like part.py", []),
            ("Hold +/- 0.2 mm on what loads.json lists", []),
            // Relative paths and patterns.
            ("Run ./file.py and ../lib/file.py, then read D/loads.json", ["D/loads.json"]),
            ("Run ./file.py", []), ("Run (../file.py) or parts/file.py", []),
            ("Keep ${HOME}/file.py and parts/**/file.py out", []),
            // Web addresses.
            ("See https://example.com/a/loads.json and D/loads.json", ["D/loads.json"]),
            ("M3 / M4 per https://example.com/-/loads.json and D/part.py", ["D/part.py"]),
            ("See git+ssh://D/part.py, 2-https://D/part.py, x-file://D/part.py and D/loads.json", ["D/loads.json"]),
            ("See -file://D/part.py and https:// D/loads.json", ["file://D/part.py", "D/loads.json"]),
            // Spaces in a path.
            ("Merge D/My Parts/old bracket.py and D/part.py", ["D/My Parts/old bracket.py", "D/part.py"]),
            ("Merge D/My Parts/v2.json files/rib.scad", ["D/My Parts/v2.json files/rib.scad"]),
            ("Merge \"D/My Parts/old bracket.py\" and 'D/part.py'", ["D/My Parts/old bracket.py", "D/part.py"]),
            ("Merge file://D/My%20Parts/old%20bracket.py", ["file://D/My%20Parts/old%20bracket.py"]),
            // A folder is no part of a file name after it.
            ("The parts in D/My Parts go with D/part.py", ["D/part.py"]),
            ("Save the results in D/new and D/My Parts/, as loads.json does", []),
            // What follows and precedes a path.
            ("Import D/part.py.", ["D/part.py"]), ("D/part.py, D/loads.json; done", ["D/part.py", "D/loads.json"]),
            ("Import D/part.py.Then widen it", ["D/part.py"]), ("D/part.py\nD/loads.json", ["D/part.py", "D/loads.json"]),
            ("(D/part.py) [the loads](D/loads.json)", ["D/part.py", "D/loads.json"]),
            ("<D/part.py> `D/loads.json`", ["D/part.py", "D/loads.json"]), ("**D/part.py**", ["D/part.py"]),
            ("1.D/part.py 2)D/loads.json", ["D/part.py", "D/loads.json"]),
            ("source=D/part.py|loads:D/loads.json", ["D/part.py", "D/loads.json"]),
            ("Join D/part.py+D/loads.json", ["D/part.py", "D/loads.json"]), ("D/part.py(the old one)", ["D/part.py"]),
            ("Import D/lib.py/gear.py and D/notes.py.txt", ["D/lib.py/gear.py", "D/notes.py.txt"]),
            // Scripts written without spaces.
            ("「D/部品/板.json」とD、D/part.pyを比べて", ["D/部品/板.json", "D/part.py"]),
            ("请导入：D/part.py、D/loads.json。公差 +/- 0.2 mm", ["D/part.py", "D/loads.json"]),
            ("Возьми D/part.py и/или D/loads.json", ["D/part.py", "D/loads.json"]),
            // Missing files the user can only have meant as files.
            ("Hold +/- 0.2 mm and import D/missing.json", ["D/missing.json"]),
            ("Import \"D/My Parts/no such part.py\" and D/My Parts/missing.py", ["D/My Parts/no such part.py", "D/My Parts/missing.py"]),
            ("Import (D/none/missing.py), D/missing.json.", ["D/none/missing.py", "D/missing.json"]),
            ("Import ~/LAD-missing/part.py", ["~/LAD-missing/part.py"]),
            ("Import file://D/My%20missing.py", ["file://D/My%20missing.py"])
        ]
        let folder = directory.path + "/"
        for (request, expected) in requests {
            let references = SourceImport.references(in: request.replacingOccurrences(of: "D/", with: folder))
            XCTAssertEqual(references.map { $0.text.replacingOccurrences(of: folder, with: "D/") }, expected, request)
        }
    }

    /// On another Mac, or once the file is gone, the text alone doesn't tell.
    func testRecognizesASpellingAlreadyRead() {
        let request = "Hold +/- 0.2 mm and widen /Users/another-account/My Parts/old bracket.py, please"
        XCTAssertTrue(SourceImport.references(in: request).isEmpty)
        let path = "/Users/another-account/My Parts/old bracket.py"
        XCTAssertEqual(SourceImport.references(in: request, captured: [path: path]).map(\.text), [path])
    }

    /// Counts this thread's own time, as other tests share the processor.
    func testFindingFilesInALongLineTakesNoTime() {
        for text in ["a / b ", " /", "/x.py ", "https://example.com/-/a.json ", "/", "a.", "a-", ".py", "a://"] {
            let line = String(repeating: text, count: 80_000 / text.utf8.count), start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = SourceImport.references(in: line)
            XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9, 5, text)
        }
    }

    func testLoadsExactUTF8TextAndStableHashAndCodableSnapshot() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("Part ünicode.fs")
        let content = "FeatureScript 2500;\n// café and dimensions\nconst radius = 12.5 * millimeter;\n"
        try Data(content.utf8).write(to: source)
        let result = try SourceImport.load(urls: [source, source])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].name, "Part ünicode.fs")
        XCTAssertEqual(result[0].path, source.resolvingSymlinksInPath().path)
        XCTAssertEqual(result[0].content, content)
        XCTAssertEqual(result[0].fileExtension, "fs")
        XCTAssertEqual(result[0].sha256, SHA256.hexDigest(Data(content.utf8)))
        XCTAssertEqual(try JSONDecoder().decode([SourceAttachment].self, from: JSONEncoder().encode(result)), result)
        // Source snapshot remains useful after the original file disappears.
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(result[0].content, content)
    }

    /// The bytes EF BB BF, which some editors begin a file with.
    func testKeepsByteOrderMarksWhereverTheyAre() throws {
        let directory = try temporaryDirectory(), mark = Data([0xEF, 0xBB, 0xBF]), text = Data("width = 23\r\n".utf8)
        for (index, bytes) in [mark + text, mark + mark + text, mark + mark + mark + text, text + mark + text, text + mark].enumerated() {
            let file = directory.appendingPathComponent("part \(index).py")
            try bytes.write(to: file)
            let attachment = try XCTUnwrap(SourceImport.load(urls: [file]).first)
            XCTAssertEqual(Array(attachment.content.utf8), Array(bytes))
            XCTAssertEqual(attachment.data, bytes)
            XCTAssertEqual(attachment.byteCount, bytes.count)
            XCTAssertEqual(attachment.sha256, SHA256.hexDigest(bytes))
        }
        let utf16 = "width = 23\n".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        for (name, bytes) in [("mark.py", mark), ("marks.py", mark + mark + Data("\n".utf8)), ("utf16.py", Data([0xFF, 0xFE] + utf16)),
                              ("utf16-big.py", Data([0xFE, 0xFF] + "width".utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })),
                              ("utf16-unmarked.py", Data(utf16))] {
            let file = directory.appendingPathComponent(name)
            try bytes.write(to: file)
            XCTAssertThrowsError(try SourceImport.load(urls: [file]), name)
        }
    }

    func testMissingInvalidEmptyAndUnsupportedFilesFailWithPaths() throws {
        let directory = try temporaryDirectory()
        let missing = directory.appendingPathComponent("missing.fs")
        XCTAssertThrowsError(try SourceImport.load(urls: [missing])) { XCTAssertTrue($0.localizedDescription.contains(missing.path)) }
        for (name, bytes) in [("empty.fs", Data(" \n\t".utf8)), ("invalid.fs", Data([0xff, 0xfe, 0xff])), ("binary.fs", Data([65, 0, 66])), ("part.pdf", Data("source".utf8))] {
            let file = directory.appendingPathComponent(name)
            try bytes.write(to: file)
            XCTAssertThrowsError(try SourceImport.load(urls: [file]), name)
        }
        XCTAssertThrowsError(try SourceImport.load(urls: [URL(string: "https://example.com/part.fs")!]))
        XCTAssertThrowsError(try SourceImport.load(urls: [URL(string: "file://other-computer/tmp/part.fs")!]))
    }

    /// macOS counts many formats as images that it doesn't decode. Their files
    /// are files like any other, but the design agent may still try to show one.
    func testOnlyFilesOfImagesLADCanReadAreImages() throws {
        let directory = try temporaryDirectory(), pdf = Data("%PDF-1.6\n%âãÏÓ\n".utf8)
        for (name, identifier) in [("part.ai", "com.adobe.illustrator.ai-image"), ("part.xbm", "public.xbitmap-image")] {
            let type = try XCTUnwrap(UTType(identifier)), file = directory.appendingPathComponent(name)
            XCTAssertTrue(try XCTUnwrap(UTType(filenameExtension: file.pathExtension)).conforms(to: .image), name)
            XCTAssertFalse(SourceImport.isImageURL(file), name)
            XCTAssertFalse(SourceImport.imageTypes.contains { type.conforms(to: $0) }, name)
            XCTAssertThrowsError(try SourceImport.imageAttachment(data: pdf, path: file.path)) {
                XCTAssertEqual($0.localizedDescription, "LAD can't read this kind of image: \(type.localizedDescription ?? ""). Attach it as a PNG or JPEG instead.")
            }
        }
        // Images only where an app such as LibreOffice says so.
        for ext in ["dxf", "wmf", "emf", "cgm"] { XCTAssertFalse(SourceImport.isImageURL(directory.appendingPathComponent("part.\(ext)")), ext) }
        for type in SourceImport.imageTypes {
            for ext in type.tags[.filenameExtension] ?? [] {
                XCTAssertTrue(SourceImport.isImageURL(directory.appendingPathComponent("part.\(ext.uppercased())")), "\(type) \(ext)")
            }
        }
    }

    @MainActor
    func testAnImageThatCannotBeAttachedIsRefusedForItsOwnReason() async throws {
        let directory = try temporaryDirectory(), png = try ImageAttachmentTestImage.png(.systemRed)
        // The size in a PNG's header, with the header's checksum.
        func resized(_ header: [UInt8]) -> Data { png.prefix(16) + Data(header) + png.dropFirst(33) }
        let damaged = "The file is damaged or not an image."
        let images: [(String, Data, String)] = [
            ("notes.png", Data("not an image".utf8), damaged), ("short.jpg", Data([0xFF]), damaged), ("empty.png", Data(), "The image is empty."),
            ("empty.svg", Data(), "The image is empty."),
            ("wide.png", resized([0, 0, 0x4E, 0x20, 0, 0, 0, 10, 8, 6, 0, 0, 0, 0x51, 0x73, 0x6E, 0x4D]),
             "The image is \(20_000.formatted()) × 10 pixels. Choose one with at most \(16_384.formatted()) on a side and 64 million in all."),
            ("text.svg", Data("not a drawing".utf8), "The SVG could not be drawn. It is damaged or not an SVG drawing.")
        ]
        for (name, bytes, reason) in images {
            let file = directory.appendingPathComponent(name)
            try bytes.write(to: file)
            XCTAssertTrue(SourceImport.isImageURL(file), name)
            do {
                _ = try await Task.detached { try SourceImport.load(urls: [file]) }.value
                XCTFail("Loaded \(name).")
            } catch { XCTAssertEqual(error.localizedDescription, "\(reason)\n\n\(file.resolvingSymlinksInPath().path)") }
        }
    }

    func testRejectsDirectoriesPipesAndOversizeSourcesWithoutBlocking() throws {
        let directory = try temporaryDirectory()
        let folder = directory.appendingPathComponent("folder.fs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try SourceImport.load(urls: [folder]))
        let fifo = directory.appendingPathComponent("pipe.fs")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let start = Date()
        XCTAssertThrowsError(try SourceImport.load(urls: [fifo]))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        let large = directory.appendingPathComponent("large.fs")
        try Data(repeating: 65, count: SourceImport.maximumFileBytes + 1).write(to: large)
        XCTAssertThrowsError(try SourceImport.load(urls: [large]))
    }

    func testEnforcesTotalAndAttachmentCountLimits() throws {
        let directory = try temporaryDirectory()
        var urls: [URL] = []
        for index in 0..<5 {
            let file = directory.appendingPathComponent("part-\(index).fs")
            try Data(repeating: 65, count: index < 3 ? 750_000 : 1).write(to: file)
            urls.append(file)
        }
        XCTAssertThrowsError(try SourceImport.load(urls: Array(urls.prefix(3))))
        XCTAssertThrowsError(try SourceImport.load(urls: urls))
        XCTAssertEqual(try SourceImport.load(urls: Array(urls.prefix(2))).count, 2)
    }

    func testImportsKiCadBoardWithoutTruncatingItsContents() throws {
        let directory = try temporaryDirectory()
        let board = directory.appendingPathComponent("Main board.kicad_pcb")
        let contents = "(kicad_pcb\n  (version 20241229)\n; " + String(repeating: "x", count: 948_780) + "\n)\n"
        try Data(contents.utf8).write(to: board)
        let urls = SourceImport.references(in: "Use \"\(board.path)\".").map(\.url)
        XCTAssertEqual(urls, [board])
        let attachment = try XCTUnwrap(SourceImport.load(urls: urls).first)
        XCTAssertEqual(attachment.fileExtension, "kicad_pcb")
        XCTAssertEqual(attachment.content, contents)
    }
}
