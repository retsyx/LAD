import AppKit
import CryptoKit
import Foundation

/// A coordinated read/write baseline. Never stored in the portable package.
struct ProjectFileOrigin: Sendable, Equatable {
    let readID = UUID()
    var url: URL
    var sha256: String
    let disk: Disk?

    init(url: URL, data: Data) {
        self.url = Self.canonicalURL(url)
        sha256 = SHA256.hexDigest(data)
        disk = Disk(of: self.url.deletingLastPathComponent())
    }

    /// The disk the file is on, which can come back at another place while
    /// another one takes its name.
    struct Disk: Sendable, Equatable {
        let name: String
        private let uuid: String
        private let root: URL
        /// The path of the file's folder on it.
        private let folder: [String]

        /// Shared disks have no lasting identity.
        fileprivate init?(of folder: URL) {
            guard let values = try? folder.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey, .volumeURLKey, .volumeIsLocalKey]),
                  values.volumeIsLocal == true, let uuid = values.volumeUUIDString, let name = values.volumeName,
                  let root = values.volume?.resolvingSymlinksInPath(), folder.pathComponents.starts(with: root.pathComponents) else { return nil }
            self.uuid = uuid; self.name = name; self.root = root
            self.folder = Array(folder.pathComponents.dropFirst(root.pathComponents.count))
        }

        /// Whether the disk is where it has the folder at this place.
        func isAt(_ place: URL) -> Bool {
            let place = place.resolvingSymlinksInPath().path
            return isMounted(at: root) && folder(in: root).path == place || folders.contains { $0.path == place }
        }

        /// Where the folder is on each disk with this identity.
        var folders: [URL] {
            (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).filter(isMounted).map(folder)
        }

        private func isMounted(at root: URL) -> Bool {
            // A new URL, as one can remember a disk that has gone.
            (try? URL(fileURLWithPath: root.path, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == uuid
        }

        private func folder(in root: URL) -> URL {
            folder.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }.resolvingSymlinksInPath()
        }
    }

    func matches(_ other: URL) -> Bool {
        other.isFileURL && url.path == Self.canonicalURL(other).path
    }

    /// A package is presented as a document. Keep a stable URL spelling when
    /// Foundation discovers that its on-disk representation is a directory.
    static func documentURL(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        return URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: false)
    }

    static func canonicalURL(_ url: URL) -> URL {
        documentURL(url.standardizedFileURL.resolvingSymlinksInPath())
    }
}

struct ProjectSaveConflict: LocalizedError, Sendable, Equatable {
    /// What a save would replace.
    enum Content { case newerVersion, laterLAD, anotherProject, unreadable }

    var file: ProjectFileOrigin
    var content = Content.newerVersion
    var errorDescription: String? {
        switch content {
        case .newerVersion, .laterLAD: "The design was also changed elsewhere. Choose which version to keep."
        case .anotherProject: "Another design is in this one’s place. Choose which to keep."
        case .unreadable: "The design’s file can’t be read. Choose what to keep."
        }
    }

    /// Reading the same file again finds the same conflict.
    static func == (left: Self, right: Self) -> Bool {
        left.file.url == right.file.url && left.file.sha256 == right.file.sha256
    }
}

/// The open design's file is gone, or its place is taken by something else.
struct ProjectFileMissing: LocalizedError, Sendable {
    var errorDescription: String? {
        "The design changed outside LAD. Open the latest .lad file before continuing, or save a separate copy."
    }
}

/// The design is saved, but under its former filename.
struct ProjectRenameFailure: LocalizedError {
    var reason: any Error
    var errorDescription: String? { "The design’s file could not be renamed. \(reason.localizedDescription)" }
}

/// The window holds nothing that a file could keep.
struct ProjectNotSavable: LocalizedError {
    var errorDescription: String? { "This window has no design to save yet." }
}

/// LAD still holds the design in a file the user wants to replace. Its window
/// would go on showing the old design, and could save it over the new one.
struct ProjectFileInUse: LocalizedError, CustomNSError {
    var name: String
    /// Its last window closed, with changes that are not in the file yet.
    var isClosing = false

    var errorDescription: String? {
        "“\(name)” \(isClosing ? "has not finished saving" : "is open in another window"). Choose another name or place."
    }
    /// Save panels run in another process, which gets only what is in here.
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
}

/// The design a window showed last can't be found, or can't be reached for now.
struct ProjectUnavailable: LocalizedError, Sendable {
    var errorDescription: String?
    /// The disk that isn't connected still has the design's file.
    var isOnDisk = false
}

/// Asks what to do when a design's file and its window both have changes the
/// other lacks.
@MainActor
enum ProjectSaveConflictPrompt {
    enum Choice { case keepBoth, useNewer, overwrite, cancel }

    static func choose(_ conflict: ProjectSaveConflict, in window: NSWindow) async -> Choice {
        choice(await alert(conflict).beginSheetModal(for: window))
    }

    /// Quitting asks without a window to attach the question to.
    static func chooseModally(_ conflict: ProjectSaveConflict) -> Choice {
        choice(alert(conflict).runModal())
    }

    static func alert(_ conflict: ProjectSaveConflict) -> NSAlert {
        let alert = NSAlert(), name = "“\(conflict.file.url.deletingPathExtension().lastPathComponent)”"
        switch conflict.content {
        case .newerVersion:
            alert.messageText = "\(name) was also changed elsewhere."
            alert.informativeText = "Keep Both saves your version as a copy and opens the newer version. Overwrite replaces the newer version with yours."
        case .laterLAD:
            alert.messageText = "\(name) was also changed in a later version of LAD."
            alert.informativeText = "Keep Both saves your version as a copy and leaves the newer version as it is. Overwrite replaces the newer version with yours."
        case .anotherProject:
            alert.messageText = "Another design is in the place of \(name)."
            alert.informativeText = "Keep Both saves your design as a copy and opens the other one. Overwrite deletes the other design."
        case .unreadable:
            alert.messageText = "\(name) can’t be read."
            alert.informativeText = "Keep Both saves your version as a copy and leaves the file as it is. Overwrite replaces the file with your version."
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: conflict.content == .anotherProject ? "Use Other Design" : "Use Newer Version")
        alert.addButton(withTitle: "Overwrite").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }

    private static func choice(_ response: NSApplication.ModalResponse) -> Choice {
        switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue {
        case 0: return .keepBoth
        case 1: return .useNewer
        case 2: return .overwrite
        default: return .cancel
        }
    }
}
