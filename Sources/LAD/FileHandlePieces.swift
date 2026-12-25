import Foundation

extension FileHandle {
    /// At most `count` of the next bytes, or none at the end of the file. A
    /// loop over a large file holds one piece at a time; pieces of
    /// `read(upToCount:)` stay in memory until the calling task ends.
    func piece(upToCount count: Int) throws -> Data? {
        try autoreleasepool { try read(upToCount: count) }
    }
}
