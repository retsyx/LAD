import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A source or image snapshot travels with the design conversation, so later requests
/// and reopened projects do not depend on the original file still existing.
struct SourceAttachment: Codable, Sendable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var path: String
    var content: String
    var sha256: String
    /// Exact portable image bytes. Text source snapshots leave this nil.
    var imageData: Data? = nil

    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var isImage: Bool { imageData != nil }
    var data: Data { imageData ?? Data(content.utf8) }
    var byteCount: Int { imageData?.count ?? content.utf8.count }
}

/// A local source file named in a prompt.
struct SourceReference: Sendable {
    /// As written, which every account and Mac reads alike.
    var text: String
    /// The file it names on this Mac now.
    var url: URL

    /// The path its attachment has once read.
    var filePath: String { url.standardizedFileURL.resolvingSymlinksInPath().path }
}

extension ProjectQueuedRequest {
    var sourceReferences: [SourceReference] { SourceImport.references(in: content, captured: capturedSources) }

    /// The path of the attachment holding the file a reference names. The one
    /// recorded when the file was read counts even where the reference names
    /// another file now, or none.
    func capturedPath(of reference: SourceReference) -> String? {
        guard ["", "localhost"].contains(reference.url.host?.lowercased() ?? "") else { return nil }
        let paths = (attachments ?? []).map(\.path)
        if let path = capturedSources?[reference.text], paths.contains(path) { return path }
        let file = reference.filePath
        return paths.first { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path == file }
    }
}

enum SourceImport {
    static let maximumFileBytes = 1_048_576
    static let maximumTotalBytes = 2_097_152
    static let maximumFiles = 4
    static let maximumImages = 10
    static let maximumImageFileBytes = 40 * 1_048_576
    /// What a TIFF or BMP may take before it becomes a PNG: the most pixels an
    /// image may have, uncompressed.
    static let maximumUncompressedImageFileBytes = 256 * 1_048_576
    static let maximumImageTotalBytes = 128 * 1_048_576
    static let maximumAttachmentCount = maximumFiles + maximumImages
    static let maximumNameBytes = 1_024
    static let maximumImagePixels = 64_000_000
    static let maximumImageDimension = 16_384
    static let supportedExtensions: Set<String> = ["fs", "scad", "py", "json", "txt", "kicad_pcb"]
    static let supportedImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "tif", "tiff", "bmp", "webp", "avif"]
    /// The images LAD can read: those macOS decodes, and SVG. An installed app
    /// can make macOS count others as images too, as LibreOffice does with DXF.
    static let imageTypes = (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).compactMap { UTType($0) }
        .filter { $0.conforms(to: .image) } + [.svg]

    static func isImageURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        // Folder names can have image suffixes. Stat only the named item;
        // never enumerate a dropped folder or read any of its contents.
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue { return false }
        let ext = url.pathExtension
        return supportedImageExtensions.contains(ext.lowercased())
            || UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: .image).contains { type in
                imageTypes.contains { type.conforms(to: $0) }
            }
    }

    private static func isImageExtension(_ ext: String) -> Bool {
        supportedImageExtensions.contains(ext.lowercased()) || UTType(filenameExtension: ext)?.conforms(to: .image) == true
    }

    /// Keeps the image's exact bytes, whatever its format or orientation, and
    /// names it after the format they hold. TIFF and BMP are usually
    /// uncompressed, so they become an upright PNG. An SVG becomes a PNG of
    /// its drawing, for which this must run in the background. No image
    /// payload is converted into prompt text.
    static func imageAttachment(data: Data, name: String = "Pasted image", path: String? = nil) throws -> SourceAttachment {
        let named = UTType(filenameExtension: ((path ?? name) as NSString).pathExtension)
        var data = data
        if isSVG(data, named: named) {
            guard data.count <= maximumImageFileBytes else { throw imageIsTooLarge }
            data = try png(SVGPicture.draw(data))
        }
        let info = try imageSource(data, named: named)
        let bytes: Data
        let ext: String
        if info.type != .tiff, info.type != .bmp {
            guard data.count <= maximumImageFileBytes else { throw imageIsTooLarge }
            guard let suffix = info.type == .jpeg ? "jpg" : info.type.preferredFilenameExtension else {
                throw LADError.message("The image's format is not supported.")
            }
            bytes = data
            ext = suffix
            // Decode a bounded thumbnail as well as reading the header, so a
            // damaged payload cannot become a seemingly valid attachment.
            guard thumbnail(info.source, maximumDimension: 256) != nil else {
                throw LADError.message("The image could not be decoded.")
            }
        } else {
            guard let image = thumbnail(info.source, maximumDimension: max(info.width, info.height)) else {
                throw LADError.message("The image could not be decoded.")
            }
            bytes = try png(image)
            ext = "png"
            guard bytes.count <= maximumImageFileBytes else {
                throw LADError.message("This image is larger than \(maximumImageFileBytes / 1_048_576) MiB as a PNG. Attach it as a JPEG or HEIC file instead.")
            }
        }
        let id = UUID()
        let basename = (name as NSString).lastPathComponent
        let stem = (basename as NSString).deletingPathExtension
        let filename = "\(stem.isEmpty ? "Image" : stem).\(ext)"
        return SourceAttachment(id: id, name: filename, path: path ?? "clipboard://\(id.uuidString)",
                                content: "", sha256: SHA256.hexDigest(bytes), imageData: bytes)
    }

    static func mergeAttachments(existing: [SourceAttachment], added: [SourceAttachment]) throws -> [SourceAttachment] {
        let candidates = existing.filter { old in !added.contains(where: { $0.path == old.path }) } + added
        var identities = Set<String>()
        let result = candidates.filter { attachment in
            identities.insert(attachment.isImage ? "image:\(attachment.sha256)" : "source:\(attachment.path)").inserted
        }
        try validateAttachments(result)
        return result
    }

    /// Checks a set of attachments against the per-request limits and each
    /// one's record. Payloads are checked once, when `imageAttachment` or
    /// `load` makes them, so saved attachments' bytes are trusted.
    static func validateAttachments(_ attachments: [SourceAttachment]) throws {
        guard attachments.count <= maximumAttachmentCount, Set(attachments.map(\.id)).count == attachments.count else {
            throw LADError.message("The prompt contains too many attachments or duplicate attachment IDs.")
        }
        let sources = attachments.filter { !$0.isImage }
        let images = attachments.filter(\.isImage)
        guard sources.count <= maximumFiles, sources.reduce(0, { $0 + $1.byteCount }) <= maximumTotalBytes else {
            throw LADError.message("Attach at most four source files, totaling no more than 2 MiB, per request.")
        }
        guard images.count <= maximumImages, images.reduce(0, { $0 + $1.byteCount }) <= maximumImageTotalBytes else {
            throw LADError.message("Attach at most ten images, totaling no more than \(maximumImageTotalBytes / 1_048_576) MiB, per request.")
        }
        for attachment in attachments {
            guard !attachment.name.isEmpty, attachment.name.utf8.count <= maximumNameBytes,
                  !attachment.path.isEmpty, attachment.path.utf8.count <= 16_384 else {
                throw LADError.message("An attachment has an invalid name or file reference.")
            }
            if attachment.isImage {
                guard attachment.content.isEmpty, attachment.byteCount > 0, attachment.byteCount <= maximumImageFileBytes,
                      isImageExtension(attachment.fileExtension) else {
                    throw LADError.message("An attached image is empty, invalid, or exceeds the \(maximumImageFileBytes / 1_048_576) MiB image limit.")
                }
            } else {
                guard attachment.byteCount > 0, attachment.byteCount <= maximumFileBytes else {
                    throw LADError.message("An attached source file is empty, invalid, or exceeds the source size limit.")
                }
            }
        }
    }

    private static let imageIsTooLarge = LADError.message("Choose an image no larger than \(maximumImageFileBytes / 1_048_576) MiB.")

    private static func isSVG(_ data: Data, named: UTType?) -> Bool {
        guard !data.isEmpty, CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) == nil else { return false }
        return named?.conforms(to: .svg) == true || SVGPicture.isSVG(data)
    }

    private static func png(_ image: CGImage) throws -> Data {
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw LADError.message("The image could not be prepared for the prompt.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw LADError.message("The image could not be prepared for the prompt.")
        }
        return encoded as Data
    }

    /// `named` is the type the image's name stands for.
    private static func imageSource(_ data: Data, named: UTType?) throws -> (source: CGImageSource, type: UTType, width: Int, height: Int) {
        guard !data.isEmpty else { throw LADError.message("The image is empty.") }
        guard data.count <= maximumUncompressedImageFileBytes else { throw imageIsTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, let sourceType = CGImageSourceGetType(source),
              let type = UTType(sourceType as String), type.conforms(to: .image) else {
            let decoded = CGImageSourceCopyTypeIdentifiers() as? [String] ?? []
            guard let named, named.conforms(to: .image), !decoded.contains(named.identifier) else {
                throw LADError.message("The file is damaged or not an image.")
            }
            throw LADError.message("LAD can't read this kind of image: \(named.localizedDescription ?? named.identifier). Attach it as a PNG or JPEG instead.")
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue, width > 0, height > 0 else {
            throw LADError.message("The image is damaged.")
        }
        guard width <= maximumImageDimension, height <= maximumImageDimension, width <= maximumImagePixels / height else {
            throw LADError.message("The image is \(width.formatted()) × \(height.formatted()) pixels. Choose one with at most \(maximumImageDimension.formatted()) on a side and \(maximumImagePixels / 1_000_000) million in all.")
        }
        let orientation = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
        guard (1...8).contains(orientation) else { throw LADError.message("The image has invalid orientation metadata.") }
        return (source, type, width, height)
    }

    private static func thumbnail(_ source: CGImageSource, maximumDimension: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension
        ] as CFDictionary)
    }

    /// The local source files a prompt names, each spelling once.
    ///
    /// A path starts with `/`, `~/` or `file://`, but not inside a word
    /// ("and/or", "mm/s") or a relative path ("./part.py"), and ends on the
    /// same line, at the first source extension that makes it an existing file.
    /// The spaces in it need no quotes, so where there is no such file, the text
    /// may just as well be prose, such as "M3 / M4 as in part.py" or a folder
    /// and a later file name. It is then a path, to be reported as missing, only
    /// if it is quoted, has no spaces, or has them only in a folder that exists.
    ///
    /// `captured` holds the spellings already read, on this Mac or another one.
    /// No directory enumeration, nested import resolution or shell is involved.
    static func references(in prompt: String, captured: [String: String]? = nil) -> [SourceReference] {
        let source = prompt as NSString
        let whole = NSRange(location: 0, length: source.length)
        let remote = remoteAddress.matches(in: prompt, range: whole).reduce(into: IndexSet()) { $0.insert(integersIn: Range($1.range(at: 1))!) }
        let ends = pathEnd.matches(in: prompt, range: whole).map { NSMaxRange($0.range) }
        var result: [SourceReference] = []
        var seen = Set<String>()
        var position = 0, nextEnd = 0
        for start in pathStart.matches(in: prompt, range: whole).map(\.range) where start.location >= position {
            while nextEnd < ends.count, ends[nextEnd] <= NSMaxRange(start) { nextEnd += 1 }
            // No path is longer, even one of percent-encoded characters.
            let limit = min(source.length, start.location + 3 * Int(PATH_MAX))
            // A path seldom holds one more extension, let alone eight.
            let near = ends[nextEnd...].prefix(8).prefix { $0 <= limit }
            guard let furthest = near.last else { continue }
            let lineEnd = source.rangeOfCharacter(from: pathBreaks, range: NSRange(location: start.location, length: furthest - start.location))
            let last = lineEnd.location == NSNotFound ? furthest : lineEnd.location
            let candidates = near.prefix { $0 <= last }.compactMap { end -> (range: NSRange, reference: SourceReference)? in
                let range = NSRange(location: start.location, length: end - start.location)
                guard !remote.intersects(integersIn: Range(range)!) else { return nil }
                return reference(source.substring(with: range)).map { (range, $0) }
            }
            guard let named = candidates.first(where: { captured?[$0.reference.text] != nil })
                    ?? candidates.first(where: { isFile($0.reference.url) })
                    ?? candidates.first(where: { isClearlyPath($0.reference, at: $0.range, in: source) }) else { continue }
            position = NSMaxRange(named.range)
            if seen.insert(named.reference.text).inserted { result.append(named.reference) }
        }
        return result
    }

    /// An address is the first group. What can precede "://" is looked at only
    /// once, from its start, as text without spaces can be long.
    private static let remoteAddress = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+.-])(?=[A-Za-z0-9+.-][A-Za-z0-9+.-]*://)[A-Za-z0-9+.-]*?\b(?!file://)([A-Za-z][A-Za-z0-9+.-]*://[^\s\"'`<>“”‘’][^\s\"'`<>“”‘’]*)"#,
        options: .caseInsensitive)
    private static let pathStart = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_/])(?:file://|~/|(?<!(?<![\p{L}\p{N}_.)\]}”’])\.{1,2})/)"#, options: .caseInsensitive)
    /// A source extension that no more of the file's name follows. The text of
    /// scripts written without spaces can come right after it.
    private static let pathEnd = try! NSRegularExpression(
        pattern: #"\.(?:kicad_pcb|scad|json|txt|py|fs)(?![A-Za-z0-9_/\\~@$%^=-])"#, options: .caseInsensitive)
    private static let quotes = CharacterSet(charactersIn: "\"'`“”‘’")
    private static let pathBreaks = quotes.union(CharacterSet(charactersIn: "\r\n<>"))

    private static func reference(_ text: String) -> SourceReference? {
        guard text.lowercased().hasPrefix("file://") else {
            return SourceReference(text: text, url: URL(fileURLWithPath: (text as NSString).expandingTildeInPath, isDirectory: false).standardizedFileURL)
        }
        // This handles percent-encoded spaces as well as human-written file:///
        // paths containing literal spaces.
        guard let url = URL(string: text), url.isFileURL else { return nil }
        return SourceReference(text: text, url: url.standardizedFileURL)
    }

    private static func isFile(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Whether text that names no existing file still can only be a path.
    private static func isClearlyPath(_ reference: SourceReference, at range: NSRange, in prompt: NSString) -> Bool {
        func character(_ index: Int) -> Unicode.Scalar? {
            prompt.length > index && index >= 0 ? Unicode.Scalar(prompt.character(at: index)) : nil
        }
        let before = character(range.location - 1), after = character(NSMaxRange(range))
        if let before, let after, quotes.contains(before), quotes.contains(after) { return true }
        // What precedes the slash can belong to it, as in "+/-", "${HOME}/a.py"
        // and "**/a.py", and more of the name can follow, as in "a.py.bak".
        if let before, "+-*~.…)]}>$%&@#\\^".unicodeScalars.contains(before) { return false }
        if after == ".", let next = character(NSMaxRange(range) + 1), CharacterSet.alphanumerics.contains(next) { return false }
        guard reference.text.contains(where: \.isWhitespace) else { return true }
        let folder = reference.url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        return !reference.url.lastPathComponent.contains(where: \.isWhitespace)
            && FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Call from a background task: file I/O and hashing may take time. Every
    /// named file must succeed; a missing source never silently becomes a guess.
    static func load(urls: [URL]) throws -> [SourceAttachment] {
        var unique: [URL] = []
        var seen = Set<String>()
        for url in urls {
            guard url.isFileURL, url.host == nil || url.host == "" || url.host?.lowercased() == "localhost" else {
                throw failure("Only local files are supported.", path: url.absoluteString)
            }
            let normalized = url.standardizedFileURL.resolvingSymlinksInPath()
            if seen.insert(normalized.path).inserted { unique.append(normalized) }
        }
        guard unique.count <= maximumAttachmentCount else {
            throw LADError.message("The prompt contains too many attachments.")
        }
        guard unique.filter({ isImageURL($0) }).count <= maximumImages,
              unique.filter({ !isImageURL($0) }).count <= maximumFiles else {
            throw LADError.message("Attach at most four source files and ten images per request.")
        }
        var sourceBytes = 0, imageBytes = 0
        var attachments: [SourceAttachment] = []
        for url in unique {
            if isImageURL(url) {
                let uncompressed = ["tif", "tiff", "bmp"].contains(url.pathExtension.lowercased())
                let data = try readRegularFile(url, maximumBytes: uncompressed ? maximumUncompressedImageFileBytes : maximumImageFileBytes,
                                               kind: "image")
                let attachment: SourceAttachment
                do { attachment = try imageAttachment(data: data, name: url.lastPathComponent, path: url.path) }
                catch { throw failure(error.localizedDescription, path: url.path) }
                guard attachment.byteCount <= maximumImageTotalBytes - imageBytes else {
                    throw LADError.message("Image attachments exceed the \(maximumImageTotalBytes / 1_048_576) MiB total limit.")
                }
                imageBytes += attachment.byteCount
                attachments.append(attachment)
                continue
            }
            guard supportedExtensions.contains(url.pathExtension.lowercased()) else {
                throw failure("Choose a .fs, .scad, .py, .json, .txt or .kicad_pcb source file.", path: url.path)
            }
            let data = try readRegularFile(url, maximumBytes: maximumFileBytes, kind: "source")
            guard let text = String(exactUTF8: data), !text.contains("\0") else {
                throw failure("The source must be UTF-8 text, not a binary file.", path: url.path)
            }
            let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
            guard !text.trimmingCharacters(in: whitespace).isEmpty else {
                throw failure("The source file is empty.", path: url.path)
            }
            let contentBytes = Data(text.utf8)
            guard contentBytes.count <= maximumTotalBytes - sourceBytes else {
                throw LADError.message("Source attachments exceed the 2 MiB total limit. Attach fewer files or a smaller design source.")
            }
            sourceBytes += contentBytes.count
            let digest = SHA256.hexDigest(contentBytes)
            attachments.append(SourceAttachment(name: url.lastPathComponent, path: url.path, content: text, sha256: digest))
        }
        try validateAttachments(attachments)
        return attachments
    }

    private static func readRegularFile(_ url: URL, maximumBytes: Int, kind: String) throws -> Data {
        // O_NONBLOCK prevents a named pipe from hanging the UI's import job.
        // Resolve symlinks once, then reject a final-component symlink swap.
        let descriptor = url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW) } ?? -1
        }
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            throw failure("Could not read the source file (\(reason)). Check the path and file permissions.", path: url.path)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw failure("Choose a regular source file, not a directory or device.", path: url.path)
        }
        guard info.st_size <= maximumBytes else {
            throw failure("The \(kind) file exceeds its size limit.", path: url.path)
        }
        var data = Data()
        do {
            while let chunk = try file.piece(upToCount: min(65_536, maximumBytes + 1 - data.count)), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= maximumBytes else {
                    throw failure("The \(kind) file exceeds its size limit.", path: url.path)
                }
            }
        } catch let error as LADError { throw error }
        catch { throw failure("Could not read the source file: \(error.localizedDescription)", path: url.path) }
        return data
    }

    private static func failure(_ message: String, path: String) -> LADError {
        .message("\(message)\n\n\(path)")
    }
}

extension String {
    /// Text whose UTF-8 is exactly these bytes. Foundation's decoding leaves out a leading byte order mark.
    init?(exactUTF8 bytes: Data) {
        guard let text = String(data: bytes, encoding: .utf8) else { return nil }
        self = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? String(decoding: bytes, as: UTF8.self) : text
    }
}
