import Darwin
import Foundation

/// The files a save adds to a design's package, which are left over unless the
/// save is published. Each is noted outside the package before it appears
/// there, so that the design's next save knows them after LAD was interrupted.
///
/// Nothing in the package tells that a file is left over. A synced folder can
/// bring another Mac's newer version file by file, its manifest last, and
/// until then its files look the same. So LAD removes only files it added
/// itself and nothing has replaced or changed since, and only while the
/// package still has the version they were added to.
final class ProjectPackageAdditions {
    /// The app sets this at launch. Other hosts use the temporary folder.
    static var folder = FileManager.default.temporaryDirectory.appendingPathComponent("LAD Unfinished Saves", isDirectory: true)
    static var caches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LAD/Unfinished Saves", isDirectory: true)
    }

    private struct File: Codable {
        var path: String
        /// Missing for the file that takes the content of each one in a folder
        /// first. Its random name is LAD's own.
        var identity: Identity?
    }

    /// Tells a file from one that takes its place.
    private struct Identity: Codable, Equatable {
        var inode: UInt64
        var created: Int
        var createdNanoseconds: Int
        var byteCount: Int64

        init?(of url: URL) {
            var information = stat()
            guard lstat(url.path, &information) == 0, information.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = information.st_ino
            created = information.st_birthtimespec.tv_sec
            createdNanoseconds = information.st_birthtimespec.tv_nsec
            byteCount = information.st_size
        }
    }

    private let package: URL
    /// The hash of the package's manifest, which says what the package had
    /// before the save.
    private let version: String
    private var files: [File] = []
    /// iCloud leaves files with such an ending alone.
    private let unfinished = ".\(UUID().uuidString).nosync"
    private var folders = Set<String>()
    /// Named after the package's inode, which a renamed design keeps. Locked
    /// while a process saves, so that it is never taken for an interrupted one.
    private let notes: URL
    private var descriptor: Int32

    var isEmpty: Bool { files.isEmpty }

    /// Begins a save, with what interrupted ones of the same version left.
    init(to package: URL, version: String) {
        self.package = package
        self.version = version
        var information = stat()
        notes = Self.folder.appendingPathComponent(lstat(package.path, &information) == 0 ? String(information.st_ino) : UUID().uuidString)
        descriptor = Self.open(notes, creating: false)
        guard descriptor >= 0 else { return }
        let lines = (try? FileHandle(fileDescriptor: descriptor).readToEnd())?.split(separator: 10) ?? []
        if let first = lines.first, first.elementsEqual(version.utf8) {
            files = lines.dropFirst().compactMap { try? JSONDecoder().decode(File.self, from: $0) }
        } else { ftruncate(descriptor, 0) }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    private static func open(_ notes: URL, creating: Bool) -> Int32 {
        Darwin.open(notes.path, O_RDWR | O_APPEND | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | (creating ? O_CREAT : 0), 0o600)
    }

    /// Adds a file, which has its name only once it has its content.
    func add(_ data: Data, as path: String) throws {
        let folder = (path as NSString).deletingLastPathComponent, target = package.appendingPathComponent(path, isDirectory: false)
        let source = target.deletingLastPathComponent().appendingPathComponent(unfinished, isDirectory: false)
        if folders.insert(folder).inserted { note(File(path: (folder as NSString).appendingPathComponent(unfinished))) }
        do {
            try data.write(to: source, options: .withoutOverwriting)
            let file = try FileHandle(forWritingTo: source)
            defer { try? file.close() }
            try file.synchronize()
            let identity = Identity(of: source)
            note(File(path: path, identity: identity))
            try ExclusiveRename.move(source, to: target)
            // Some drives number a file anew.
            if let moved = Identity(of: target), moved != identity { note(File(path: path, identity: moved)) }
        } catch {
            unlink(source.path)
            throw error
        }
    }

    private func note(_ file: File) {
        files.append(file)
        if descriptor < 0, files.count == 1 {
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            descriptor = Self.open(notes, creating: true)
        }
        guard descriptor >= 0, var line = try? JSONEncoder().encode(file) else { return }
        if files.count == 1 { line = Data("\(version)\n".utf8) + line }
        line.append(10)
        try? FileHandle(fileDescriptor: descriptor).write(contentsOf: line)
        fsync(descriptor)
    }

    /// Ends the save, removing every added file that the package doesn't use.
    func finish(using used: Set<String>) {
        for file in files where !used.contains(file.path) {
            guard let target = try? ProjectPackage.safeURL(file.path, in: package), let found = Identity(of: target),
                  file.path.hasSuffix(".nosync") || found == file.identity else { continue }
            unlink(target.path)
        }
        files = []
        if descriptor >= 0 { unlink(notes.path) }
    }
}
