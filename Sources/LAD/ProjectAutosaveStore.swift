import Foundation
import Darwin
import os

/// Serializes incremental project packages in place, or into the default folder.
/// All file coordination and package work stays off the main actor.
actor ProjectAutosaveStore {
    nonisolated static var defaultDirectory: URL {
        ProjectSaveLocation.directory()
    }

    nonisolated var managedDirectory: URL { rootDirectory ?? defaultDirectoryProvider() }
    private nonisolated let rootDirectory: URL?
    private nonisolated let defaultDirectoryProvider: @Sendable () -> URL
    private var saved: [UUID: SavedFile] = [:]
    private nonisolated let conflictVersions: ProjectConflictVersions
    private nonisolated let observations = OSAllocatedUnfairLock(initialState: Observations())

    /// The files as this writer last wrote or checked them, for a quick look
    /// from the main actor.
    private struct Observations {
        struct File {
            var url: URL
            var fingerprint: Fingerprint
            /// A newer version the window has not heard of yet.
            var isUnreported = false
        }
        var files: [UUID: File] = [:]
        var writing = false
    }

    private struct Fingerprint: Equatable {
        var size: UInt64
        /// Missing when the manifest isn't the one saved, so that no file matches.
        var modified: Date?
        var inode: UInt64
        var manifestInode: UInt64
    }

    /// A disk or folder that isn't there.
    private enum MissingPlace {
        case disk(String), folder(String)

        /// What `folder` lacks.
        init?(_ folder: URL) {
            if let disk = Self.missingDisk(of: folder) { self = .disk(disk); return }
            var isDirectory: ObjCBool = false
            guard !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) || !isDirectory.boolValue else { return nil }
            self = .folder(ProjectSaveLocation.displayName(for: folder))
        }

        static func missingDisk(of folder: URL) -> String? {
            let path = folder.standardizedFileURL.pathComponents
            guard path.count > 2, path[1] == "Volumes" else { return nil }
            let disk = URL(fileURLWithPath: "/Volumes/\(path[2])", isDirectory: true).resolvingSymlinksInPath()
            return (try? disk.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true ? nil : path[2]
        }

        func opening(_ name: String) -> ProjectUnavailable {
            switch self {
            case .disk(let disk): ProjectUnavailable(errorDescription: "“\(name)” is on the disk “\(disk)”, which is not connected. Connect it and open the design again, or start a new design.")
            case .folder(let folder): ProjectUnavailable(errorDescription: "“\(name)” is in \(folder), which is not available. Open the design once it is, or start a new design.")
            }
        }

        /// `alternative` is what helps when it can't be brought back.
        func saving(or alternative: String = "save a separate copy") -> ProjectUnavailable {
            switch self {
            case .disk(let disk): ProjectUnavailable(errorDescription: "The disk “\(disk)” is not connected. Connect it, or \(alternative).", isOnDisk: true)
            case .folder(let folder): ProjectUnavailable(errorDescription: "The folder “\(folder)” is not available. Put it back, or \(alternative).")
            }
        }
    }

    private struct SavedFile {
        var url: URL
        var sequence: Int
        var fingerprint: Fingerprint
        var origin: ProjectFileOrigin
        var sourceOrigin: ProjectFileOrigin?
        var managesFilename: Bool
    }

    /// Bind the ownership fingerprint to the bytes written while the
    /// coordinator still excludes other writers.
    private struct WriteReceipt {
        var url: URL
        var fingerprint: Fingerprint
        var origin: ProjectFileOrigin
    }

    /// Where a program that doesn't coordinate its writes can meet a save.
    enum SaveStep { case checked, published }
    private nonisolated let didReach: (@Sendable (SaveStep, URL) -> Void)?

    /// How long a design can take to arrive and be read while LAD looks for
    /// any that it can open.
    private nonisolated let readingLimit: TimeInterval

    /// `didReach` lets tests change the file in the middle of a save.
    init(rootDirectory: URL? = nil,
         defaultDirectoryProvider: @escaping @Sendable () -> URL = { ProjectSaveLocation.directory() },
         conflictVersions: ProjectConflictVersions = .iCloud, readingLimit: TimeInterval = 10,
         didReach: (@Sendable (SaveStep, URL) -> Void)? = nil) {
        self.didReach = didReach
        self.rootDirectory = rootDirectory?.standardizedFileURL
        self.defaultDirectoryProvider = defaultDirectoryProvider
        self.conflictVersions = conflictVersions
        self.readingLimit = readingLimit
    }

    func write(project: LADProject, projectID: UUID, title: String, sequence: Int, preferredURL: URL? = nil,
               preferExactName: Bool = false, resolving conflict: ProjectSaveConflict? = nil) throws -> URL {
        do {
            return try writeFile(project: project, projectID: projectID, title: title, sequence: sequence, preferredURL: preferredURL,
                                 preferExactName: preferExactName, resolving: conflict)
        } catch {
            // A new file never takes the place of another, whatever its name.
            throw ProjectSaveFailure.describing(error, writing: preferredURL ?? saved[projectID]?.url
                ?? managedDirectory.appendingPathComponent(projectID.uuidString).appendingPathExtension("lad"))
        }
    }

    private func writeFile(project: LADProject, projectID: UUID, title: String, sequence: Int, preferredURL: URL?,
                           preferExactName: Bool, resolving conflict: ProjectSaveConflict?) throws -> URL {
        if let file = preferredURL ?? saved[projectID]?.url { try requirePlace(of: file, projectID: projectID, origin: project.fileOrigin) }
        if let previous = saved[projectID], sequence <= previous.sequence {
            guard FileManager.default.fileExists(atPath: previous.url.path) else { throw ProjectFileMissing() }
            return previous.url
        }
        observations.withLock { $0.writing = true }
        defer { observations.withLock { $0.writing = false } }
        var portable = project
        portable.projectID = projectID
        let base: String
        if let name = portable.projectName {
            try ProjectNaming.validateSavedName(name)
            base = name
        } else { base = Self.filenameStem(title) }
        let previous = saved[projectID]
        var resolvedManagedDirectory: URL?
        func managedLocation() -> URL {
            if let resolvedManagedDirectory { return resolvedManagedDirectory }
            let directory = managedDirectory
            resolvedManagedDirectory = directory
            return directory
        }
        let preferred = preferredURL.flatMap { url -> URL? in
            guard Self.isProjectFile(url), previous?.url.path == url.standardizedFileURL.path || conflict?.file.matches(url) == true ||
                    portable.fileOrigin?.matches(url) == true || isManaged(url, directory: managedLocation()) else { return nil }
            return ProjectFileOrigin.documentURL(url)
        }
        let reopened = preferred.map { portable.fileOrigin != previous?.sourceOrigin && portable.fileOrigin?.matches($0) == true } ?? false
        // Once another file of the design is open, the former one isn't its.
        // Overwriting concerns the file asked about, even when that is gone.
        let candidates = reopened || conflict != nil ? [preferred] : [previous?.url, preferred]
        var source = candidates.compactMap { $0 }.first { conflict != nil || FileManager.default.fileExists(atPath: $0.path) }
        if conflict == nil, let proposed = source,
           previous?.url.standardizedFileURL.path != proposed.standardizedFileURL.path || reopened {
            source = try ownedSource(proposed, project: portable, projectID: projectID, previous: previous)
        }
        if source == nil, previous != nil || preferred.map({ portable.fileOrigin?.matches($0) == true }) == true {
            throw ProjectFileMissing()
        }
        let managesFilename: Bool
        if let source {
            if previous?.url.standardizedFileURL.path == source.standardizedFileURL.path,
               let previous { managesFilename = previous.managesFilename }
            else { managesFilename = isManaged(source, directory: managedLocation()) }
        } else { managesFilename = true }
        let directory = source?.deletingLastPathComponent() ?? managedLocation()
        let directoryIdentity = try prepareDirectory(directory, creating: source == nil)
        defer {
            if rootDirectory == nil, directory.standardizedFileURL.path == ProjectSaveLocation.cloudDirectory().standardizedFileURL.path {
                ProjectFolderIcon.apply(to: directory, identity: directoryIdentity)
            }
        }
        func written(_ receipt: WriteReceipt) {
            remember(receipt, projectID: projectID, sequence: sequence, sourceOrigin: portable.fileOrigin, managesFilename: managesFilename)
        }
        // An opened file outside the default folder keeps its exact filename.
        // Explicit header renaming still operates within that file's folder.
        if let source, !managesFilename, !preferExactName {
            if let url = try writeCandidate(project: portable, projectID: projectID, source: source,
                                            destination: source, previous: previous, resolving: conflict, written: written) {
                return url
            }
            throw ProjectFileMissing()
        }

        // A deliberate inline rename can reclaim its exact name after a
        // collision disappears. Ordinary autosaves retain a stable suffix.
        if preferExactName, let source {
            let destination = directory.appendingPathComponent(base).appendingPathExtension("lad")
            if let url = try writeCandidate(project: portable, projectID: projectID, source: source, destination: destination, previous: previous, resolving: conflict, written: written) {
                return url
            }
        }

        // Retain an existing collision suffix rather than renaming a project
        // every time another similarly titled project disappears.
        if let source, let matchingName = Self.matchingStem(source, stem: base) {
            let destination = directory.appendingPathComponent(matchingName).appendingPathExtension("lad")
            if let url = try writeCandidate(project: portable, projectID: projectID, source: source, destination: destination, previous: previous, resolving: conflict, written: written) {
                return url
            }
        }
        for index in 1...10_000 {
            let name = index == 1 ? base : "\(base) (\(index))"
            let destination = directory.appendingPathComponent(name).appendingPathExtension("lad")
            if let url = try writeCandidate(project: portable, projectID: projectID, source: source, destination: destination, previous: previous, resolving: conflict, written: written) {
                return url
            }
        }
        throw LADError.message("Could not choose an available design filename in \(directory.path).")
    }

    /// Whether the design's file can be looked for. Another disk can take the
    /// name of its own, which can come back under another one.
    private func requirePlace(of file: URL, projectID: UUID?, origin: ProjectFileOrigin?) throws {
        let folder = file.deletingLastPathComponent()
        if let projectID, let disk = disk(of: projectID, origin: origin, in: folder), !disk.isAt(folder) {
            guard currentFolder(on: disk, of: file, projectID: projectID) != nil else { throw MissingPlace.disk(disk.name).saving() }
            // The window follows its file there.
            throw ProjectFileMissing()
        }
        if let missing = MissingPlace(folder) { throw missing.saving() }
    }

    /// The disk `folder` was on when the design's file was last read or
    /// written in it.
    private func disk(of projectID: UUID, origin: ProjectFileOrigin?, in folder: URL) -> ProjectFileOrigin.Disk? {
        guard let last = Self.baseline(supplied: origin, prior: saved[projectID]).origin, isManaged(last.url, directory: folder) else { return nil }
        return last.disk
    }

    /// Where the folder of the design's file is now that its disk is at another
    /// place. Disks that were formatted alike can share an identity, so it is
    /// the one that has the design.
    private func currentFolder(on disk: ProjectFileOrigin.Disk, of file: URL, projectID: UUID) -> URL? {
        let number = observations.withLock { $0.files[projectID]?.fingerprint.inode }
        return disk.folders.first { folder in
            [folder.appendingPathComponent(file.lastPathComponent, isDirectory: false), number.flatMap { Self.projectFile(numbered: $0, in: folder) }]
                .contains { $0.flatMap { try? ProjectStore.projectID(at: $0) } == projectID }
        }
    }

    struct RestoredProject: Sendable {
        var project: LADProject
        var url: URL
        /// The recorded file is gone, and this can be another file of the
        /// design, such as a copy.
        var mayBeCopy = false
    }

    /// Restore the exact last project, including a renamed file, which
    /// `fileNumber` tells from copies of the design.
    /// Without a prior identity, the newest project in the default folder is the initial choice.
    func restoreRecent(preferredURL: URL?, projectID: UUID?, fileNumber: UInt64? = nil) throws -> RestoredProject? {
        guard preferredURL != nil || projectID != nil else { return newestProject() }
        let preferredURL = preferredURL.map(ProjectFileOrigin.documentURL)
        func open(_ url: URL, mayBeCopy: Bool = false) throws -> RestoredProject? {
            let snapshot = try Self.readSnapshot(from: url)
            guard projectID == nil || snapshot.project.projectID == projectID else { return nil }
            return restored(snapshot, from: url, mayBeCopy: mayBeCopy)
        }
        var directories = [managedDirectory]
        if projectID != nil, let preferredURL {
            let parent = preferredURL.deletingLastPathComponent().standardizedFileURL
            if parent.path != managedDirectory.standardizedFileURL.path { directories.insert(parent, at: 0) }
        }
        if let preferredURL {
            // The file itself, before another one that took its former name.
            if let fileNumber, Self.packageInode(preferredURL) != fileNumber,
               let renamed = directories.lazy.compactMap({ Self.projectFile(numbered: fileNumber, in: $0) }).first,
               (try? ProjectStore.projectID(at: renamed)) == projectID, let restored = try open(renamed) { return restored }
            if Self.isProjectFile(preferredURL), FileManager.default.fileExists(atPath: preferredURL.path),
               let restored = try open(preferredURL) { return restored }
            if let missing = MissingPlace(preferredURL.deletingLastPathComponent()) { throw missing.opening(Self.name(of: preferredURL)) }
        }
        let missing = ProjectUnavailable(errorDescription: preferredURL.map {
            "“\(Self.name(of: $0))” could not be found in \(ProjectSaveLocation.displayName(for: $0.deletingLastPathComponent())). Open its .lad file or start a new design."
        } ?? "The last LAD design could not be found. Open its .lad file or start a new design.")
        // Without its identity, any other file can be another design.
        guard let projectID else { throw missing }
        for directory in directories {
            if directory == managedDirectory, (try? prepareDirectory(directory, creating: true)) == nil { continue }
            for url in try Self.designs(in: directory) {
                // Compare identities from the manifest before loading a
                // complete history that would only be discarded. A known
                // identity must never be replaced by an unrelated project
                // merely because its own file cannot be read.
                guard (try? ProjectStore.projectID(at: url)) == projectID,
                      let restored = try? open(url, mayBeCopy: preferredURL != nil) else { continue }
                return restored
            }
        }
        throw missing
    }

    /// The newest design in the default folder that is on this Mac and can be
    /// read. Without one, a new design can start.
    private func newestProject() -> RestoredProject? {
        guard (try? prepareDirectory(managedDirectory, creating: true)) != nil else { return nil }
        let deadline = Date.now + 2 * readingLimit
        for url in (try? Self.designs(in: managedDirectory)) ?? [] where Date.now < deadline && Self.downloadingStatus(url) != .notDownloaded {
            if let snapshot = try? Self.readSnapshot(from: url, within: readingLimit) { return restored(snapshot, from: url) }
        }
        return nil
    }

    private func restored(_ snapshot: (project: LADProject, fingerprint: Fingerprint), from url: URL, mayBeCopy: Bool = false) -> RestoredProject {
        let documentURL = ProjectFileOrigin.documentURL(url)
        if let id = snapshot.project.projectID { saved[id] = SavedFile(url: documentURL, sequence: -1, fingerprint: snapshot.fingerprint, origin: snapshot.project.fileOrigin!, sourceOrigin: snapshot.project.fileOrigin, managesFilename: isManaged(documentURL, directory: managedDirectory)) }
        return RestoredProject(project: snapshot.project, url: documentURL, mayBeCopy: mayBeCopy)
    }

    /// The designs in a folder, the last changed one first.
    private nonisolated static func designs(in folder: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            .compactMap { url -> (url: URL, changed: Date)? in
                guard url.pathExtension.lowercased() == "lad", let values = try? url.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink != true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.changed > $1.changed }.map(\.url)
    }

    private nonisolated static func name(of url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    /// The number the file system gives a design's package, which stays with
    /// it when it is renamed or saved. A copy has its own.
    nonisolated func fileNumber(of projectID: UUID, at url: URL) -> UInt64? {
        let seen = observations.withLock { $0.files[projectID] }
        let number = seen?.url.standardizedFileURL.path == url.standardizedFileURL.path ? seen?.fingerprint.inode : Self.packageInode(url)
        return number == 0 ? nil : number
    }

    nonisolated static func projectFile(numbered number: UInt64, in folder: URL) -> URL? {
        let designs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return designs.first { isProjectFile($0) && packageInode($0) == number }
    }

    nonisolated static func readProject(from url: URL) throws -> LADProject {
        try readSnapshot(from: url).project
    }

    /// Whether a design's file changed or left its place since this writer
    /// last wrote or checked it, from two file attributes. A save in progress
    /// checks for itself.
    nonisolated func hasUncheckedFile(projectID: UUID) -> Bool {
        guard let file = observations.withLock({ $0.writing ? nil : $0.files[projectID] }) else { return false }
        return file.isUnreported || (try? Self.fingerprint(file.url)) != file.fingerprint
    }

    /// The window knows of the newer version `checkFile` returned, which until
    /// then counts as unchecked.
    nonisolated func newerFileWasReported(projectID: UUID) {
        observations.withLock { $0.files[projectID]?.isUnreported = false }
    }

    /// What became of an open design's file.
    enum FileState: Sendable {
        /// Still the file last read or written here.
        case unchanged
        /// Gone, or not the file of this design that a save expects.
        case missing
        case newer(NewerFile)
    }

    struct NewerFile: Sendable {
        var project: LADProject
        /// Where the file is now. LAD on another Mac renames it with the design.
        var url: URL
        /// See `givenName(of:at:)`.
        var givenName: String?
        /// While iCloud has a later version, its name is still to come.
        var isLatest = true
    }

    /// Finds the design's file, also under a new name in its folder, and
    /// reads it when it has that or is no longer the one last read or written
    /// here. `savedSequence` is the last save the window knows of, and
    /// `readsName` reads the file for its name. Throws while only part of it
    /// has arrived.
    func checkFile(projectID: UUID, origin: ProjectFileOrigin?, at url: URL, movedTo moved: URL? = nil, savedSequence: Int,
                   readsName: Bool = false) throws -> FileState {
        guard var located = locateFile(projectID: projectID, origin: origin, at: url, movedTo: moved, savedSequence: savedSequence) else { return .missing }
        located.removeAllCachedResourceValues()
        let status = Self.downloadingStatus(located)
        // iCloud may know of a newer file before it has any of it.
        if let status, status != .current { try? FileManager.default.startDownloadingUbiquitousItem(at: located) }
        let prior = saved[projectID].flatMap { $0.origin.matches(located) ? $0 : nil }
        // The window is about to learn of this save and the file's name.
        if let prior, prior.sequence > savedSequence, (try? Self.fingerprint(located)) == prior.fingerprint { return .unchanged }
        let supplied = origin.flatMap { $0.matches(located) ? $0 : nil }
        let (expected, fingerprint) = Self.baseline(supplied: supplied, prior: prior)
        let isRenamed = readsName || located.path != url.standardizedFileURL.path
        if !isRenamed, let fingerprint, (try? Self.fingerprint(located)) == fingerprint {
            observe(located, fingerprint: fingerprint, projectID: projectID)
            return .unchanged
        }
        if status == .notDownloaded { throw LADError.message("The design is still being downloaded.") }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<(LADProject?, Fingerprint), Error>?
        coordinator.coordinate(readingItemAt: located, options: [], error: &coordinationError) { readable in
            outcome = Result {
                // The file can be renamed just before its turn to be read.
                let isRenamed = isRenamed || readable.lastPathComponent != located.lastPathComponent
                let current = try Self.fingerprint(readable)
                let observed = ProjectFileOrigin(url: readable, data: try ProjectStore.readArchive(from: readable))
                if !isRenamed, observed.sha256 == expected?.sha256 { return (nil, current) }
                return (try ProjectStore.read(from: readable), current)
            }
            if isManaged(readable, directory: located.deletingLastPathComponent()) {
                located = located.deletingLastPathComponent().appendingPathComponent(readable.lastPathComponent, isDirectory: false)
            }
        }
        guard let outcome else { throw coordinationError ?? NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError) }
        let (project, current) = try outcome.get()
        observe(located, fingerprint: current, projectID: projectID, isUnreported: project != nil)
        guard let project else { return .unchanged }
        return .newer(NewerFile(project: project, url: ProjectFileOrigin.documentURL(located),
                                givenName: givenName(of: project, at: located), isLatest: status == nil || status == .current))
    }

    /// The name someone gave the design's file itself, in the default folder,
    /// where a design and its file share one.
    nonisolated func givenName(of project: LADProject, at url: URL) -> String? {
        let url = Self.spelledAsOnDisk(url)
        guard !Self.isNamed(url, after: project.projectName ?? Self.filenameStem(project.revisions.last?.model.title ?? "Untitled design")),
              isManaged(url, directory: managedDirectory) else { return nil }
        return Self.projectName(ofFileAt: url)
    }

    /// `givenName(of:at:)` for a design that is being opened. LAD can have
    /// named its file after an earlier version, and not have renamed it since;
    /// such a name still changes with the title. While iCloud has a later
    /// version, the title that goes with the name is still to come.
    nonisolated func givenName(ofOpening project: LADProject, at url: URL) -> String? {
        guard let name = givenName(of: project, at: url) else { return nil }
        if project.projectName == nil {
            let titles = ["Untitled design"] + project.revisions.map(\.model.title)
            let file = Self.spelledAsOnDisk(url)
            guard !titles.contains(where: { Self.isNamed(file, after: Self.filenameStem($0)) }) else { return nil }
        }
        let status = Self.downloadingStatus(url)
        return status == nil || status == .current ? name : nil
    }

    /// A path can have the name in another case than the file.
    private nonisolated static func spelledAsOnDisk(_ url: URL) -> URL {
        guard let name = (try? url.resourceValues(forKeys: [.nameKey]))?.name else { return url }
        return url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
    }

    /// Whether LAD names a file so for a design of that name, also with a
    /// number that tells it from another.
    nonisolated static func isNamed(_ url: URL, after name: String) -> Bool {
        matchingStem(url, stem: name) == url.deletingPathExtension().lastPathComponent
    }

    /// The name a design takes from its file. File URLs spell accented
    /// characters differently, and a file can have a name designs can't.
    nonisolated static func projectName(ofFileAt url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        return (try? ProjectNaming.userName(name)) ?? filenameStem(name)
    }

    private nonisolated static func downloadingStatus(_ url: URL) -> URLUbiquitousItemDownloadingStatus? {
        (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
    }

    /// The design's file, also when it was renamed in its folder: the same
    /// package, or the one at `moved`, where the system saw it go. A file that
    /// only holds the same design, such as a copy the user made, is never
    /// taken for it while the design's own is there, even under its former
    /// name. This one may be unreadable for now.
    func locateFile(projectID: UUID, origin: ProjectFileOrigin?, at url: URL, movedTo moved: URL? = nil, savedSequence: Int) -> URL? {
        var url = URL(fileURLWithPath: url.path, isDirectory: false)
        // Its disk can have come back at another place.
        let formerFolder = url.deletingLastPathComponent()
        if let disk = disk(of: projectID, origin: origin, in: formerFolder), !disk.isAt(formerFolder) {
            guard let current = currentFolder(on: disk, of: url, projectID: projectID) else { return nil }
            url = current.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        }
        let inode = Self.packageInode(url), isThere = inode != nil || FileManager.default.fileExists(atPath: url.path)
        let folder = url.deletingLastPathComponent()
        func holdsAnotherDesign(_ url: URL) -> Bool {
            guard let found = try? ProjectStore.projectID(at: url) else { return false }
            return found != projectID
        }
        if !isThere, let moved, isManaged(moved, directory: folder), FileManager.default.fileExists(atPath: moved.path), !holdsAnotherDesign(moved) {
            return ProjectFileOrigin.documentURL(moved)
        }
        let former = isThere ? url : nil
        // The last look can also have been at another file of the design that
        // the window showed before, or at one a save has just renamed.
        guard let known = observations.withLock({ $0.files[projectID] }), known.fingerprint.inode != 0, known.fingerprint.inode != inode,
              // Only the folder's path resolves while the file is gone.
              (known.url.lastPathComponent == url.lastPathComponent && (isManaged(known.url, directory: folder) || isManaged(known.url, directory: formerFolder))) ||
                saved[projectID].map({ $0.sequence > savedSequence && $0.url == known.url }) == true else { return former }
        guard let renamed = Self.projectFile(numbered: known.fingerprint.inode, in: folder),
              !holdsAnotherDesign(renamed) else { return former }
        let place = ProjectFileOrigin.documentURL(renamed)
        observe(place, fingerprint: known.fingerprint, projectID: projectID)
        return place
    }

    /// The question to ask about what is in the design's place, whatever it is.
    func fileConflict(at url: URL, projectID: UUID) -> ProjectSaveConflict {
        let content: ProjectSaveConflict.Content
        do { content = try ProjectStore.read(from: url, caching: false).projectID == projectID ? .newerVersion : .anotherDesign }
        catch { content = Self.isUnsupported(url) ? .laterLAD : .unreadable }
        return ProjectSaveConflict(file: Self.observed(url), content: content)
    }

    /// What tells the item at a design's place from any other: its manifest,
    /// or the item itself while it has none that can be read.
    private nonisolated static func observed(_ url: URL) -> ProjectFileOrigin {
        if let manifest = try? ProjectStore.readArchive(from: url) { return ProjectFileOrigin(url: url, data: manifest) }
        let items = [url, url.appendingPathComponent("project.json")].map { item in
            var information = stat()
            guard lstat(item.path, &information) == 0 else { return "none" }
            let modified = information.st_mtimespec
            return "\(information.st_ino) \(information.st_mode & S_IFMT) \(information.st_size) \(modified.tv_sec).\(modified.tv_nsec)"
        }
        return ProjectFileOrigin(url: url, data: Data(items.joined(separator: "\n").utf8))
    }

    /// Whether a name is taken, also by a link that leads nowhere.
    private nonisolated static func isOccupied(_ url: URL) -> Bool {
        var information = stat()
        return lstat(url.path, &information) == 0
    }

    /// Whether a later version of LAD wrote the file. Waiting doesn't change that.
    nonisolated static func isUnsupported(_ url: URL) -> Bool { ProjectPackage.isUnsupported(at: url) }

    private func observe(_ url: URL, fingerprint: Fingerprint, projectID: UUID, isUnreported: Bool = false) {
        observations.withLock { $0.files[projectID] = Observations.File(url: url, fingerprint: fingerprint, isUnreported: isUnreported) }
    }

    /// Saves a complete design beside `url` as a design of its own, named
    /// after it as Finder names a copy. `existing` is an earlier copy to bring
    /// up to date.
    func saveCopy(_ project: LADProject, identity: UUID, beside url: URL, replacing existing: URL? = nil) throws -> (url: URL, origin: ProjectFileOrigin) {
        try requirePlace(of: url, projectID: project.projectID, origin: project.fileOrigin)
        var stem = url.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 200 { stem.removeLast() }
        let directory = url.deletingLastPathComponent()
        var destination = existing, number = 1
        while destination == nil {
            let candidate = directory.appendingPathComponent(number == 1 ? "\(stem) copy.lad" : "\(stem) copy \(number).lad", isDirectory: false)
            if Self.isOccupied(candidate) { number += 1 } else { destination = candidate }
        }
        var copy = project
        copy.projectID = identity
        copy.projectName = Self.projectName(ofFileAt: destination!)
        copy.fileOrigin = nil
        return (destination!, try writeCopy(copy, to: destination!, preserving: url))
    }

    // Conflict versions are looked up, downloaded and settled beside the
    // writer, which goes on saving the open design meanwhile.

    nonisolated func unresolvedConflictVersions(of url: URL) async -> [ProjectConflictVersion] {
        await Task.detached { [conflictVersions] in conflictVersions.unresolved(url) }.value
    }

    /// Saves a version iCloud set aside beside the open design, as a design of
    /// its own. Only then may iCloud delete it.
    nonisolated func keepConflictVersion(_ version: ProjectConflictVersion, of url: URL) async throws -> URL {
        let project = try await Task.detached(priority: .userInitiated) {
            defer { ProjectStore.releaseCache(for: version.url) }
            do { return try Self.readProject(from: version.url) }
            catch { throw ProjectSaveFailure.describing(error, reading: version.url) }
        }.value
        let copy = try await saveCopy(project, identity: UUID(), beside: url)
        // One that stays is offered again another time.
        try? await discardConflictVersion(version, of: url)
        return copy.url
    }

    nonisolated func discardConflictVersion(_ version: ProjectConflictVersion, of url: URL) async throws {
        try await Task.detached { [conflictVersions] in try conflictVersions.resolve(version, url) }.value
    }

    /// Explicit Save As uses the same writer so it cannot race an autosave to
    /// an open project. Replacement here is authorized by the save panel.
    @discardableResult
    func writeCopy(_ project: LADProject, to url: URL, preserving sourceURL: URL? = nil, projectID sourceID: UUID? = nil) throws -> ProjectFileOrigin {
        do { return try writeCopyFile(project, to: url, preserving: sourceURL, projectID: sourceID) }
        catch { throw ProjectSaveFailure.describing(error, writing: url) }
    }

    private func writeCopyFile(_ project: LADProject, to url: URL, preserving sourceURL: URL?, projectID sourceID: UUID?) throws -> ProjectFileOrigin {
        if let missing = MissingPlace(url.deletingLastPathComponent()) { throw missing.saving(or: "choose another folder") }
        func protectSource(at destination: URL) throws {
            let matchesPath = sourceURL.map {
                ProjectFileOrigin.canonicalURL($0).path == ProjectFileOrigin.canonicalURL(destination).path
            } ?? false
            let matchesIdentity = sourceID.map { id in
                (try? ProjectStore.projectID(at: destination)) == id
            } ?? false
            guard !matchesPath, !matchesIdentity else {
                throw LADError.message("Choose a different filename to keep the open design’s complete history.")
            }
        }
        try protectSource(at: url)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<WriteReceipt, Error>?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writable in
            outcome = Result {
                try protectSource(at: writable)
                // Explicit replacement publishes a fully prepared package, including
                // when the destination contains a different project's identity.
                return try Self.receipt(at: writable, manifest: try Self.publish(project, to: writable))
            }
        }
        guard let outcome else { throw coordinationError ?? NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError) }
        let written = try outcome.get()
        for id in Array(saved.keys) where saved[id]?.url.standardizedFileURL.path == written.url.standardizedFileURL.path {
            if id == project.projectID, let sequence = saved[id]?.sequence {
                remember(written, projectID: id, sequence: sequence, sourceOrigin: project.fileOrigin,
                         managesFilename: saved[id]!.managesFilename)
            }
            else { saved.removeValue(forKey: id) }
        }
        return written.origin
    }

    /// Puts a complete new package in place of whatever is there, which stays
    /// whole when that fails. `overwriting` also replaces a folder that is
    /// closed to its owner, and `beforePublication` can still refuse it.
    static func publish(_ project: LADProject, to url: URL, preparedIn directory: (URL) -> URL? = replacementDirectory,
                        overwriting: Bool = false, beforePublication: (() throws -> Void)? = nil) throws -> Data {
        let manager = FileManager.default, folder = url.deletingLastPathComponent(), container = directory(folder)
        let staging = container?.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            ?? folder.appendingPathComponent(".LAD-copy-\(UUID().uuidString).lad", isDirectory: true)
        defer {
            ProjectStore.releaseCache(for: staging)
            try? manager.removeItem(at: container ?? staging)
        }
        let manifest = try ProjectStore.write(project, to: staging, thumbnail: project.thumbnailData)
        try beforePublication?()
        var information = stat()
        if lstat(url.path, &information) != 0 {
            try ExclusiveRename.move(staging, to: url)
        } else if information.st_mode & S_IFMT == S_IFLNK {
            // The link goes, never the item it leads to.
            let target = try manager.destinationOfSymbolicLink(atPath: url.path)
            try manager.removeItem(at: url)
            do { try ExclusiveRename.move(staging, to: url) }
            catch { try? manager.createSymbolicLink(atPath: url.path, withDestinationPath: target); throw error }
        } else {
            // Such a folder can't be moved aside.
            let mode = information.st_mode & ~S_IFMT, isClosed = overwriting && information.st_mode & S_IFMT == S_IFDIR && mode & S_IRWXU != S_IRWXU
            if isClosed { chmod(url.path, mode | S_IRWXU) }
            do { _ = try manager.replaceItemAt(url, withItemAt: staging, options: .usingNewMetadataOnly) }
            catch where (try? ProjectStore.readArchive(from: url)) != manifest {
                if isClosed { chmod(url.path, mode) }
                throw error
            } catch {} // Only removing the former item failed.
        }
        if lstat(url.path, &information) == 0, information.st_flags & UInt32(UF_HIDDEN) != 0 {
            _ = chflags(url.path, information.st_flags & ~UInt32(UF_HIDDEN))
        }
        return manifest
    }

    /// A place to prepare what goes into `folder`, on its volume so that a
    /// rename publishes it. The folder itself serves only where there is no
    /// such place: iCloud hides an item with a leading dot in Finder, and it
    /// stays hidden under its final name.
    static func replacementDirectory(for folder: URL) -> URL? {
        let manager = FileManager.default
        guard let directory = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true) else { return nil }
        var here = stat(), there = stat()
        if stat(directory.path, &here) == 0, stat(folder.path, &there) == 0, here.st_dev == there.st_dev { return directory }
        try? manager.removeItem(at: directory)
        return nil
    }

    /// The folder to save in. LAD makes the one for new designs, but none
    /// around it: those are the user's, or on a disk that isn't connected.
    @discardableResult
    private func prepareDirectory(_ directoryURL: URL, creating: Bool) throws -> ProjectFolderIdentity? {
        let manager = FileManager.default
        if let missing = MissingPlace(directoryURL) {
            guard creating, case .folder = missing, MissingPlace(directoryURL.deletingLastPathComponent()) == nil else {
                throw creating ? missing.saving(or: "choose another folder for new designs in Settings") : missing.saving()
            }
            do { try manager.createDirectory(at: directoryURL, withIntermediateDirectories: false) }
            catch {
                guard Self.isOccupied(directoryURL) else { throw error }
            }
        }
        let attributes = try manager.attributesOfItem(atPath: directoryURL.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw LADError.message("The design save location must be a directory.")
        }
        return ProjectFolderIdentity(attributes: attributes)
    }

    private func writeCandidate(project: LADProject, projectID: UUID, source: URL?, destination: URL, previous: SavedFile?, resolving conflict: ProjectSaveConflict?,
                                written: @escaping (WriteReceipt) -> Void) throws -> URL? {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<URL?, Error>?
        let moving = source.map { $0.standardizedFileURL.path != destination.standardizedFileURL.path } ?? false
        // Overwriting can replace a file that isn't a readable version of this design.
        let replaces = conflict != nil && source.map { (try? ProjectStore.read(from: $0).projectID) != projectID } ?? false
        let accessor: (URL?, URL) -> Void = { old, target in
            outcome = Result {
                let expected = destination.deletingLastPathComponent().resolvingSymlinksInPath()
                guard Self.isProjectFile(target), old.map(Self.isProjectFile) ?? true,
                      target.deletingLastPathComponent().resolvingSymlinksInPath() == expected,
                      old.map({ $0.deletingLastPathComponent().resolvingSymlinksInPath() == expected }) ?? true else {
                    throw LADError.message("The design location changed while saving. Open the design again.")
                }
                if Self.isOccupied(target), target.standardizedFileURL.path != old?.standardizedFileURL.path {
                    // Existing files at a new title are collisions, even when
                    // they happen to contain a copy of the same project ID.
                    if moving {
                        // On a case-insensitive volume, the requested spelling
                        // can resolve to this very file. A different inode is
                        // always a collision, even if it has the same ID/data.
                        guard let old, try Self.isCaseAlias(old, target) else { return nil }
                    } else {
                        guard try self.canUpdate(target, project: project, projectID: projectID, previous: previous, resolving: conflict) else { return nil }
                    }
                }
                if let old {
                    // Ownership is checked here, under the write coordinator.
                    // A removed/replaced source cannot become a new destination.
                    func checkOwnership() throws {
                        guard try self.canUpdate(old, project: project, projectID: projectID, previous: previous, resolving: conflict) else {
                            throw ProjectFileMissing()
                        }
                    }
                    try checkOwnership()
                    self.didReach?(.checked, old)
                    // Preparing the save takes time, in which a program that
                    // doesn't coordinate can write. Its version isn't replaced.
                    let manifest = replaces ? try Self.publish(project, to: old, overwriting: true, beforePublication: checkOwnership)
                        : try ProjectStore.write(project, to: old, thumbnail: project.thumbnailData, beforePublication: checkOwnership)
                    self.didReach?(.published, old)
                    let saved = try Self.receipt(at: old, manifest: manifest)
                    // Known before the file is renamed: one that keeps its
                    // former name must not look changed by someone else.
                    written(saved)
                    guard moving else { return saved.url }
                    coordinator.item(at: old, willMoveTo: target)
                    do { try ProjectStore.rename(old, to: target) }
                    catch { throw ProjectRenameFailure(reason: error) }
                    coordinator.item(at: old, didMoveTo: target)
                    let renamed = try Self.receipt(at: target, manifest: manifest)
                    written(renamed)
                    return renamed.url
                }
                let manifest = try ProjectStore.write(project, to: target, thumbnail: project.thumbnailData)
                let saved = try Self.receipt(at: target, manifest: manifest)
                written(saved)
                return saved.url
            }
        }
        if moving, let source {
            coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: .forReplacing, error: &coordinationError) {
                accessor($0, $1)
            }
        } else {
            coordinator.coordinate(writingItemAt: destination, options: replaces ? .forReplacing : [], error: &coordinationError) { accessor(source, $0) }
        }
        if let outcome {
            return try outcome.get()
        }
        throw coordinationError ?? NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError)
    }

    private func canUpdate(_ url: URL, project: LADProject, projectID: UUID, previous: SavedFile?,
                           resolving conflict: ProjectSaveConflict?) throws -> Bool {
        let isAnswered = conflict?.file.matches(url) == true
        // The answer was about this item, or nothing is in the way any more.
        if isAnswered, !Self.isOccupied(url) || Self.observed(url).sha256 == conflict?.file.sha256 { return true }
        let supplied = project.fileOrigin.flatMap { $0.matches(url) ? $0 : nil }
        let prior = previous.flatMap { $0.origin.matches(url) ? $0 : nil }
        let (baseline, fingerprint) = Self.baseline(supplied: supplied, prior: prior)
        let current = try? Self.fingerprint(url)
        if let current, fingerprint == current { return true }
        // An item that can't be read is never taken for the design's file.
        guard current != nil, let manifest = try? ProjectStore.readArchive(from: url) else {
            if isAnswered { throw fileConflict(at: url, projectID: projectID) }
            return false
        }
        let observed = ProjectFileOrigin(url: url, data: manifest)
        if observed.sha256 == baseline?.sha256 { return true }
        if isAnswered { throw fileConflict(at: url, projectID: projectID) }
        if baseline != nil { throw ProjectSaveConflict(file: observed) }
        // A caller without an opening baseline may adopt an identical complete
        // document, but may never infer ownership from matching geometry alone.
        guard (try? ProjectStore.projectID(at: url)) == projectID,
              let existing = try? ProjectStore.read(from: url, caching: false), existing.projectID == projectID else { return false }
        let existingSnapshot = try ProjectArchive.split(existing)
        let proposedSnapshot = try ProjectArchive.split(project)
        guard existingSnapshot.metadata == proposedSnapshot.metadata,
              existingSnapshot.assets == proposedSnapshot.assets else {
            throw ProjectSaveConflict(file: observed)
        }
        return true
    }

    /// The version of its file an open design started from, and the attributes
    /// that identify it without reading it. The read token distinguishes a
    /// deliberate reopen from subsequent snapshots of one open session, whose
    /// own earlier writes are allowed.
    private nonisolated static func baseline(supplied: ProjectFileOrigin?, prior: SavedFile?) -> (origin: ProjectFileOrigin?, fingerprint: Fingerprint?) {
        guard supplied == prior?.sourceOrigin else { return (supplied ?? prior?.origin, nil) }
        return (prior?.origin ?? supplied, prior?.fingerprint)
    }

    private func ownedSource(_ url: URL, project: LADProject, projectID: UUID, previous: SavedFile?) throws -> URL? {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<URL?, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            outcome = Result {
                guard Self.isProjectFile(readable), try self.canUpdate(readable, project: project, projectID: projectID, previous: previous, resolving: nil) else { return nil }
                return readable
            }
        }
        if let outcome { return try outcome.get() }
        throw coordinationError ?? NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)
    }

    /// Called once this writer's design has closed or been replaced in its
    /// window. Its files stay on disk; only parsed package histories go.
    func releaseCachedProjects() {
        for file in saved.values { ProjectStore.releaseCache(for: file.url) }
    }

    private func remember(_ receipt: WriteReceipt, projectID: UUID, sequence: Int, sourceOrigin: ProjectFileOrigin?, managesFilename: Bool) {
        saved[projectID] = SavedFile(url: receipt.url, sequence: sequence, fingerprint: receipt.fingerprint, origin: receipt.origin, sourceOrigin: sourceOrigin, managesFilename: managesFilename)
        observe(receipt.url, fingerprint: receipt.fingerprint, projectID: projectID)
    }

    private nonisolated func isManaged(_ url: URL, directory: URL) -> Bool {
        Self.isProjectFile(url) &&
            url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
    }

    private nonisolated static func isProjectFile(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "lad"
    }

    /// Reads a design unless that takes longer than `limit`, as while iCloud
    /// is still delivering it.
    private nonisolated static func readSnapshot(from url: URL, within limit: TimeInterval) throws -> (project: LADProject, fingerprint: Fingerprint) {
        nonisolated(unsafe) let coordinator = NSFileCoordinator(filePresenter: nil)
        let snapshot = OSAllocatedUnfairLock<(project: LADProject, fingerprint: Fingerprint)?>(initialState: nil), done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let read = try? readSnapshot(from: url, coordinator: coordinator)
            snapshot.withLock { $0 = read }
            done.signal()
        }
        guard done.wait(timeout: .now() + limit) == .success, let read = snapshot.withLock({ $0 }) else {
            coordinator.cancel()
            throw CocoaError(.fileReadUnknown)
        }
        return read
    }

    private nonisolated static func readSnapshot(from url: URL, coordinator: NSFileCoordinator = NSFileCoordinator(filePresenter: nil)) throws -> (project: LADProject, fingerprint: Fingerprint) {
        var coordinationError: NSError?
        var outcome: Result<(project: LADProject, fingerprint: Fingerprint), Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            outcome = Result {
                // Taken first, it never stands for a version written after this one was read.
                let current = try fingerprint(readable)
                return (try ProjectStore.read(from: readable), current)
            }
        }
        if let outcome { return try outcome.get() }
        throw coordinationError ?? NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)
    }

    private nonisolated static func receipt(at url: URL, manifest: Data) throws -> WriteReceipt {
        var fingerprint = try fingerprint(url)
        // A program that doesn't coordinate can have written since. Its version
        // must not pass for the one saved here, or LAD never shows it and the
        // next save replaces it.
        if (try? ProjectStore.readArchive(from: url)) != manifest { fingerprint.modified = nil }
        return WriteReceipt(url: ProjectFileOrigin.documentURL(url), fingerprint: fingerprint, origin: ProjectFileOrigin(url: url, data: manifest))
    }

    private nonisolated static func fingerprint(_ url: URL) throws -> Fingerprint {
        let manager = FileManager.default
        let package = try manager.attributesOfItem(atPath: url.path)
        guard package[.type] as? FileAttributeType == .typeDirectory else {
            throw LADError.message("The design save location is not a LAD package.")
        }
        let manifest = try manager.attributesOfItem(atPath: url.appendingPathComponent("project.json").path)
        guard manifest[.type] as? FileAttributeType == .typeRegular else {
            throw LADError.message("The design manifest is not a regular file.")
        }
        // Directory timestamps also change for disposable/uncommitted files.
        // Bind ownership to the authoritative manifest and package identity.
        return Fingerprint(size: (manifest[.size] as? NSNumber)?.uint64Value ?? 0,
                           modified: manifest[.modificationDate] as? Date ?? .distantPast,
                           inode: (package[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                           manifestInode: (manifest[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    private nonisolated static func packageInode(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber].flatMap { ($0 as? NSNumber)?.uint64Value }
    }

    nonisolated static func filenameStem(_ title: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces).union(CharacterSet(charactersIn: "-_()"))
        let clean = title.precomposedStringWithCanonicalMapping.unicodeScalars.map { allowed.contains($0) ? String($0) : " " }.joined()
        let words = clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var result = String(words.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        // APFS limits each filename by UTF-8 bytes, not visible characters.
        // Keep room for the collision suffix and extension without splitting
        // a Unicode character or producing an invalid filesystem name.
        while result.utf8.count > 220 { result.removeLast() }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Untitled design" : result
    }

    private nonisolated static func matchingStem(_ url: URL, stem: String) -> String? {
        let name = url.deletingPathExtension().lastPathComponent
        if name.compare(stem, options: .caseInsensitive) == .orderedSame { return stem }
        guard name.hasSuffix(")"), let suffix = name.range(of: " (", options: .backwards),
              String(name[..<suffix.lowerBound]).compare(stem, options: .caseInsensitive) == .orderedSame,
              Int(name[suffix.upperBound...].dropLast()).map({ $0 >= 2 }) == true else { return nil }
        return stem + String(name[suffix.lowerBound...])
    }

    private nonisolated static func isCaseAlias(_ source: URL, _ destination: URL) throws -> Bool {
        guard source.lastPathComponent.compare(destination.lastPathComponent, options: .caseInsensitive) == .orderedSame else { return false }
        guard let first = try? fingerprint(source), let second = try? fingerprint(destination),
              first.inode != 0, first.inode == second.inode else { return false }
        // Distinct hard links on a case-sensitive volume are still separate
        // directory entries and must be treated as occupied destinations.
        let names = try FileManager.default.contentsOfDirectory(atPath: source.deletingLastPathComponent().path)
        return names.contains(source.lastPathComponent) && !names.contains(destination.lastPathComponent)
    }
}
