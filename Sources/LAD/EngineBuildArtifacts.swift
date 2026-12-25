import Darwin
import Foundation

// Darwin's Swift overlay exposes struct flock under this name, hiding the
// BSD function. Keep the binding local to the scratch-directory lease.
@_silgen_name("flock")
private func lockBuildFile(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Shared by copies of a session preview. The last copy releases its native
/// files; recipes and archives never retain this owner or its lease.
final class EngineBuildArtifacts: @unchecked Sendable {
    let folder: URL
    let containsSTEP: Bool
    private let lease: FileHandle
    private static let leaseName = ".lad-build-lease"
    private static let leaseContents = Data("LAD CAD scratch directory v1\n".utf8)
    private static let cleanupQueue = DispatchQueue(label: "LAD.CADArtifactCleanup", qos: .utility)
    private static let initialCleanup: Void = {
        let root = FileManager.default.temporaryDirectory
        cleanupQueue.async { _ = removeAbandoned(in: root) }
    }()

    /// The folder this one was made inside, kept until this one is released.
    private let parent: EngineBuildArtifacts?
    private let releaseLock = NSLock()
    private var releaseActions: [@Sendable () -> Void] = []

    private init(folder: URL, containsSTEP: Bool, lease: FileHandle, parent: EngineBuildArtifacts?) {
        self.folder = folder
        self.containsSTEP = containsSTEP
        self.lease = lease
        self.parent = parent
    }

    static func create(in root: URL, token: UUID, containsSTEP: Bool) throws -> EngineBuildArtifacts {
        try create(in: root, token: token, containsSTEP: containsSTEP, parent: nil)
    }

    /// A folder inside `parent`'s, which stays until this one is released.
    static func create(inside parent: EngineBuildArtifacts, token: UUID) throws -> EngineBuildArtifacts {
        try create(in: parent.folder, token: token, containsSTEP: false, parent: parent)
    }

    private static func create(in root: URL, token: UUID, containsSTEP: Bool,
                               parent: EngineBuildArtifacts?) throws -> EngineBuildArtifacts {
        _ = initialCleanup
        let scratch = root.appendingPathComponent("LAD-build-\(token.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: scratch) } }
        let folder = try EngineArtifact.canonicalDirectory(scratch)
        let descriptor = Darwin.open(folder.appendingPathComponent(leaseName).path,
                                     O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LADError.message("Could not reserve the CAD build directory.") }
        let lease = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard lockBuildFile(descriptor, LOCK_SH | LOCK_NB) == 0 else {
                throw LADError.message("Could not reserve the CAD build directory.")
            }
            try lease.write(contentsOf: leaseContents)
        } catch {
            try? lease.close()
            throw error
        }
        succeeded = true
        return EngineBuildArtifacts(folder: folder, containsSTEP: containsSTEP, lease: lease, parent: parent)
    }

    /// stdin carries an otherwise unused lease of the worker's own. Even if LAD
    /// crashes, the live worker keeps cleanup locked out. Its program can
    /// neither write the lease nor release LAD's.
    func workerInput() throws -> FileHandle {
        let descriptor = Darwin.open(folder.appendingPathComponent(Self.leaseName).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw LADError.message("Could not reserve the CAD worker's build directory.") }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard lockBuildFile(descriptor, LOCK_SH | LOCK_NB) == 0 else {
            throw LADError.message("Could not reserve the CAD worker's build directory.")
        }
        return input
    }

    /// Once a build's results are decoded, its request, staged inputs, logs,
    /// worker scratch files and result JSON are never read again. Only the
    /// named native outputs stay for export and measurement.
    func discardAll(except retained: Set<String>) { Self.removeContents(of: folder, except: retained) }

    private static func removeContents(of folder: URL, except retained: Set<String> = []) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name != leaseName && !retained.contains(name) {
            remove(folder.appendingPathComponent(name))
        }
    }

    /// Delete `item`, whatever a program that has ended did to it. Ordinary
    /// removal fails on folders without owner permission, locked files and
    /// folders nested too deeply for a path to name.
    @discardableResult
    private static func remove(_ item: URL) -> Bool {
        if (try? FileManager.default.removeItem(at: item)) != nil { return true }
        /// Whether `path` itself is a folder, after unlocking it. Links are
        /// not followed, so nothing outside `item` changes.
        func unlock(_ path: String) -> Bool {
            var info = stat()
            guard Darwin.lstat(path, &info) == 0 else { return false }
            if info.st_flags != 0 { Darwin.lchflags(path, 0) }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return false }
            Darwin.fchmodat(AT_FDCWD, path, 0o700, AT_SYMLINK_NOFOLLOW)
            return true
        }
        guard unlock(item.path) else { return Darwin.unlink(item.path) == 0 }
        // Move every folder found up to `item` itself, so no path grows.
        var folders = [item.path]
        while let folder = folders.popLast() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = folder + "/" + name
                if unlock(path) {
                    let moved = item.path + "/" + UUID().uuidString
                    if Darwin.rename(path, moved) == 0 { folders.append(moved) }
                } else {
                    Darwin.unlink(path)
                }
            }
            if folder != item.path { Darwin.rmdir(folder) }
        }
        return Darwin.rmdir(item.path) == 0
    }

    /// Run `action` when the last copy is released: nobody can use the build anymore.
    func whenReleased(_ action: @escaping @Sendable () -> Void) {
        releaseLock.withLock { releaseActions.append(action) }
    }

    deinit {
        for action in releaseActions { action() }
        let folder = folder
        STEPExportCache.shared.removeAll(ownedBy: folder)
        try? lease.close()
        Self.cleanupQueue.async { Self.removeReleased(folder) }
    }

    /// A process that LAD starts on another thread just as the last holder
    /// lets go shares the lease for a moment. A held lease is tried again for
    /// a while; the next launch's cleanup removes a folder held longer.
    private static func removeReleased(_ folder: URL, attempts: Int = 200) {
        guard removeIfAbandoned(folder) == .held, attempts > 1 else { return }
        cleanupQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { removeReleased(folder, attempts: attempts - 1) }
    }

    /// Only marked, unlocked build directories are eligible. Old unleased
    /// directories cannot prove that another running LAD still needs them and
    /// are deliberately left for a separately verified migration cleanup.
    @discardableResult
    static func removeAbandoned(in root: URL) -> Int {
        guard let children = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }
        return children.reduce(0) { $0 + (removeIfAbandoned($1) == .removed ? 1 : 0) }
    }

    private enum Removal { case removed, held, kept }

    private static func removeIfAbandoned(_ folder: URL) -> Removal {
        let name = folder.lastPathComponent
        guard name.hasPrefix("LAD-build-"), UUID(uuidString: String(name.dropFirst(10))) != nil else { return .kept }
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return .kept }
        defer { Darwin.close(directory) }
        var directoryInfo = stat()
        guard Darwin.fstat(directory, &directoryInfo) == 0, directoryInfo.st_uid == getuid(),
              directoryInfo.st_mode & 0o777 == 0o700 else { return .kept }
        let descriptor = Darwin.openat(directory, leaseName, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .kept }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size == leaseContents.count else { return .kept }
        guard lockBuildFile(descriptor, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK ? .held : .kept }
        var contents = Data(count: leaseContents.count)
        let count = contents.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count == leaseContents.count, contents == leaseContents else { return .kept }
        // Refuse a directory that was renamed/replaced while opening its lease.
        var current = stat()
        guard Darwin.lstat(folder.path, &current) == 0,
              current.st_dev == directoryInfo.st_dev, current.st_ino == directoryInfo.st_ino else { return .kept }
        // The marker goes last: a removal cut short, as when LAD quits, is
        // finished by the next cleanup, which skips folders without one.
        removeContents(of: folder)
        return remove(folder) ? .removed : .kept
    }
}
