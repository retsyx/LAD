import Darwin
import Foundation

/// Renames an item only where that replaces no other one.
enum ExclusiveRename {
    static func move(_ source: URL, to destination: URL) throws {
        func failure(_ code: Int32) -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
        }
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP else { throw failure(errno) }
        // exFAT, FAT and some network drives leave the check to the caller. An
        // ordinary rename still never puts a folder, such as a design, over a
        // file or over a folder with contents that appears after it.
        var existing = stat(), moved = stat()
        if lstat(destination.path, &existing) == 0 {
            // A new spelling of its name finds the item itself on these drives.
            guard lstat(source.path, &moved) == 0, existing.st_dev == moved.st_dev, existing.st_ino == moved.st_ino else {
                throw failure(EEXIST)
            }
        } else if errno != ENOENT { throw failure(errno) }
        guard rename(source.path, destination.path) == 0 else { throw failure(errno) }
    }
}
