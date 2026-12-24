import Foundation

/// Why a design could not be written or read, in words for the user. The
/// system's own description names whichever file of the design's package it was
/// working on. The header may cut off a long text, so the reason comes first.
struct ProjectSaveFailure: LocalizedError {
    var cause: any Error
    var errorDescription: String?

    static func describing(_ error: any Error, writing url: URL) -> any Error {
        if var failure = error as? ProjectRenameFailure {
            failure.reason = describing(failure.reason, writing: url)
            return failure
        }
        if isReadable(error) { return error }
        return Self(cause: error, errorDescription: description(of: error, at: url, permission: writePermission(at: url),
                                                                otherwise: "The design’s file could not be written"))
    }

    static func describing(_ error: any Error, reading url: URL) -> any Error {
        if isReadable(error) { return error }
        return Self(cause: error, errorDescription: description(of: error, at: url, permission: "You don’t have permission to open the design’s file.",
                                                                otherwise: "The design’s file could not be read"))
    }

    /// LAD's own errors stay as they are.
    private static func isReadable(_ error: any Error) -> Bool { (error as? any LocalizedError)?.errorDescription != nil }

    private static func description(of error: any Error, at url: URL, permission: @autoclosure () -> String, otherwise: String) -> String {
        let (posix, cocoa) = codes(of: error)
        switch posix {
        case ENOSPC: return "The disk is full."
        case EDQUOT: return "The storage quota on the disk is used up."
        case EROFS: return "The disk is read-only."
        case EACCES, EPERM: return permission()
        case ENAMETOOLONG: return "The design name is too long."
        case EEXIST, ENOTEMPTY: return "Another file already has this name."
        case ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ENETRESET, ENOTCONN, ECONNABORTED, ECONNRESET, ESTALE:
            return "The disk is not responding."
        case EIO, ENXIO, ENODEV: return "The disk reported an error."
        default: break
        }
        switch cocoa {
        case .fileWriteOutOfSpace: return "The disk is full."
        case .fileWriteVolumeReadOnly: return "The disk is read-only."
        case .fileWriteNoPermission, .fileReadNoPermission: return permission()
        case .fileWriteInvalidFileName: return "The disk does not allow the design’s name."
        case .fileWriteFileExists: return "Another file already has this name."
        case .ubiquitousFileUnavailable, .ubiquitousFileUbiquityServerNotAvailable: return "iCloud Drive is not available."
        case .ubiquitousFileNotUploadedDueToQuota: return "Your iCloud storage is full."
        default: break
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "The folder is not available."
        }
        // The system's words for these codes name no file.
        return posix.map { "\(otherwise): \(String(cString: strerror($0)))." } ?? "\(otherwise)."
    }

    /// The error's codes, or those of the errors it was made from.
    private static func codes(of error: any Error) -> (posix: Int32?, cocoa: CocoaError.Code?) {
        var posix: Int32?, cocoa: CocoaError.Code?, next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSPOSIXErrorDomain { posix = Int32(exactly: current.code) }
            if current.domain == NSCocoaErrorDomain, cocoa == nil { cocoa = CocoaError.Code(rawValue: current.code) }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return (posix, cocoa)
    }

    private static func writePermission(at url: URL) -> String {
        let folder = url.deletingLastPathComponent()
        if isLocked(url) { return "The design’s file is locked." }
        if isLocked(folder) { return "The folder is locked." }
        return FileManager.default.fileExists(atPath: url.path) && access(folder.path, W_OK) == 0
            ? "You don’t have permission to change the design’s file." : "You don’t have permission to save in this folder."
    }

    /// Whether Finder's Locked option is on.
    private static func isLocked(_ url: URL) -> Bool {
        var information = stat()
        return lstat(url.path, &information) == 0 && information.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
    }
}
