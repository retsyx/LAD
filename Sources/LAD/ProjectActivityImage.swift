import CryptoKit
import Darwin
import Foundation
import os

// Darwin's Swift overlay exposes struct flock under this name, hiding the
// BSD function.
@_silgen_name("flock")
private func lockFolder(_ descriptor: Int32, _ operation: Int32) -> Int32

/// An image from an agent's work, as its exact encoded bytes. A design can
/// have thousands, so LAD keeps each in a file and reads it only to show it or
/// to write it into another package. The file is LAD's own, never the one in
/// the design's package: whatever happens to the package while the design is
/// open, here, in Finder or on another Mac, its images can still be saved.
final class ProjectActivityImage: @unchecked Sendable, Equatable {
    /// The hash of the image's bytes, which names it in a package.
    let sha256: String
    let byteCount: Int
    /// The bytes as a package stores them.
    typealias Stored = (bytes: Data, codec: String)
    private let codec: String
    private let storedByteCount: Int
    private let isPNG: Bool

    private let lock = NSLock()
    /// The bytes until the file has them, or for good when it can't.
    private var bytes: Data?
    private var file: URL?

    /// A new image, in memory until `moveToFile`.
    init(_ data: Data) {
        sha256 = SHA256.hexDigest(data)
        byteCount = data.count
        codec = "raw"; storedByteCount = data.count
        isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        bytes = data
    }

    /// An image in a design's package, whose record has been checked.
    struct Saved: Sendable {
        var sha256: String
        var byteCount: Int
        var codec: String
        var storedByteCount: Int
        var file: URL
    }

    private init(_ saved: Saved) throws {
        sha256 = saved.sha256; byteCount = saved.byteCount
        codec = saved.codec; storedByteCount = saved.storedByteCount
        isPNG = true
        file = ProjectActivityImageFolder.shared?.copy(of: saved.file, byteCount: storedByteCount)
        guard file == nil else { return }
        let bytes = try Data(contentsOf: saved.file)
        guard bytes.count == storedByteCount else { throw Self.unreadable }
        self.bytes = bytes
    }

    /// The images as the package has them now.
    static func copies(of saved: [Saved]) throws -> [ProjectActivityImage] {
        let workers = min(4, saved.count), results = OSAllocatedUnfairLock(initialState: [Result<ProjectActivityImage, Error>]())
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let copies = stride(from: worker, to: saved.count, by: workers).map { index in
                autoreleasepool { Result { try ProjectActivityImage(saved[index]) } }
            }
            results.withLock { $0 += copies }
        }
        return try results.withLock { try $0.map { try $0.get() } }
    }

    deinit { if let file { ProjectActivityImageFolder.remove(file) } }

    private static let unreadable = LADError.message("An image in Tool Activity could not be read.")

    static func == (lhs: ProjectActivityImage, rhs: ProjectActivityImage) -> Bool {
        lhs === rhs || lhs.sha256 == rhs.sha256
    }

    /// Whether an activity log keeps the image.
    var isSavable: Bool { isPNG && (1...ProjectActivityEvent.maximumImageBytes).contains(byteCount) }

    /// Whether its bytes are still where LAD put them.
    var isAvailable: Bool {
        lock.withLock { bytes != nil || file.map { FileManager.default.fileExists(atPath: $0.path) } == true }
    }

    func data() throws -> Data {
        let stored = try stored()
        return try ProjectPackage.expandedAsset(stored.bytes, codec: stored.codec, byteCount: byteCount)
    }

    func stored() throws -> Stored {
        let (bytes, file) = lock.withLock { (self.bytes, self.file) }
        if let bytes { return (bytes, codec) }
        guard let file, let stored = try? Data(contentsOf: file), stored.count == storedByteCount else {
            throw Self.unreadable
        }
        return (stored, codec)
    }

    /// Gives up the memory of a new image once a file has it.
    func moveToFile() {
        ProjectActivityImageFolder.queue.async { [weak self] in
            guard let self, let bytes = lock.withLock({ self.bytes }),
                  let file = ProjectActivityImageFolder.shared?.write(bytes) else { return }
            let former = lock.withLock { () -> URL? in
                defer { self.file = file; self.bytes = nil }
                return self.file
            }
            if let former { ProjectActivityImageFolder.remove(former) }
        }
    }
}

/// The folder of the images this process has open. LAD removes it when it
/// quits, and one left by a crash when it next opens an image.
final class ProjectActivityImageFolder: Sendable {
    /// The app sets this at launch. The temporary folder, which other hosts
    /// use, loses what nobody reads for three days, and a design can stay open
    /// for longer.
    static var parent = FileManager.default.temporaryDirectory.appendingPathComponent("LAD Open Images", isDirectory: true)
    static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LAD/Open Images", isDirectory: true)
    }

    /// Nil when there is no place for one. Images then stay in memory.
    static let shared: ProjectActivityImageFolder? = {
        let folder = ProjectActivityImageFolder(in: parent)
        atexit { if let folder = ProjectActivityImageFolder.shared { try? FileManager.default.removeItem(at: folder.url) } }
        return folder
    }()
    static let queue = DispatchQueue(label: "LAD.ActivityImages", qos: .utility)

    let url: URL
    /// Held until the process ends, however it ends.
    private let lease: Int32

    init?(in parent: URL) {
        url = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])) != nil,
              let lease = Self.lock(url) else { return nil }
        self.lease = lease
        var folder = parent, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        Self.queue.async { Self.removeAbandoned(in: parent) }
    }

    private static func lock(_ folder: URL) -> Int32? {
        let descriptor = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard lockFolder(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); return nil }
        return descriptor
    }

    /// Removes the folders of processes that have ended.
    static func removeAbandoned(in parent: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] where UUID(uuidString: name) != nil {
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            guard let lease = lock(folder) else { continue }
            try? FileManager.default.removeItem(at: folder)
            Darwin.close(lease)
        }
    }

    private func newFile() -> URL { url.appendingPathComponent(UUID().uuidString, isDirectory: false) }

    /// A file with the bytes that `source` has now. Where the file system can,
    /// the two share their space until `source` changes or goes.
    func copy(of source: URL, byteCount: Int) -> URL? {
        let file = newFile()
        var information = stat()
        if clonefile(source.path, file.path, UInt32(CLONE_NOFOLLOW)) == 0, lstat(file.path, &information) == 0 {
            // A locked file's copy is locked too.
            if information.st_flags != 0 { lchflags(file.path, 0) }
            // iCloud can have removed a file's contents to save space. Reading
            // the file gets them back.
            if information.st_size == byteCount, information.st_flags & UInt32(SF_DATALESS) == 0 { return file }
            Self.remove(file)
        }
        guard let bytes = try? Data(contentsOf: source), bytes.count == byteCount else { return nil }
        return write(bytes)
    }

    func write(_ bytes: Data) -> URL? {
        let file = newFile()
        do { try bytes.write(to: file); return file }
        catch { try? FileManager.default.removeItem(at: file); return nil }
    }

    static func remove(_ file: URL) { queue.async { unlink(file.path) } }
}
