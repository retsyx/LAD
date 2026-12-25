import Darwin
import Foundation

/// Ceilings that stop a sandboxed program before it exhausts the Mac's disk or
/// memory. The engine's time limits bound its CPU.
struct EngineResourceLimits: Sendable, Equatable {
    /// Bytes a program may write in all: its native solid, STEP, preview, logs
    /// and scratch files, including those it replaces or deletes.
    var outputBytes: Int
    /// Files and folders it may add to those LAD staged in its build folder.
    var outputEntries: Int
    /// Its process's physical memory footprint, as for the native worker's.
    var memoryBytes: UInt64
    /// How long one CAD process may take, which mesh operations are told. Like
    /// the next limit, it counts `AwakeTime`.
    var processTime: Duration = .seconds(600)
    /// How long one native request may take. The largest real designs export in
    /// seconds and verify within two minutes on a busy Mac, but a motion check
    /// measures up to 2,888 clearances, for which agents wait up to an hour.
    var nativeRequestTime: Duration = .seconds(3_600)

    /// Memory stops at three quarters of the Mac's, leaving the rest of the
    /// system room to respond before a runaway program is stopped.
    static let standard = EngineResourceLimits(outputBytes: 8_000_000_000, outputEntries: 10_000,
                                               memoryBytes: ProcessInfo.processInfo.physicalMemory / 4 * 3)

    /// Room for the copies a build keeps of the inputs it imports (see
    /// `CADValidatedInputCache`): native solids of at most 512 MB each, which
    /// can be many times the size of the meshes they were read from.
    static func inputCopyBytes(forInputs sizes: [Int]) -> Int {
        sizes.reduce(0) { $0 + min(ProjectStore.maximumSTEPBytes, 64 * $1 + 4_000_000) }
    }
}

/// The time the Mac was awake since it started. A process does nothing while
/// the Mac sleeps, so a limit on its work must not count that time, as `Date`
/// and `ContinuousClock` do. The worker reads the same clock as Python's
/// `time.monotonic()`.
enum AwakeTime {
    static let now: @Sendable () -> Duration = { .nanoseconds(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
}

/// What macOS charges to one running process.
struct EngineProcessUsage: Sendable {
    /// Its physical memory footprint.
    var memoryBytes: UInt64
    /// Bytes it has written to files, counted as it writes them. So nothing a
    /// program does to a file afterwards hides it: deleting it while open,
    /// making its folder unreadable or keeping data in resource forks. The
    /// sandbox denies the one way to take space without writing.
    var writtenBytes: UInt64

    /// The usage of process `pid`, if it is still running.
    init?(of pid: pid_t) {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        memoryBytes = info.ri_phys_footprint
        writtenBytes = info.ri_logical_writes
    }
}

/// The files and folders a build folder holds.
enum EngineOutputEntries: Sendable, Equatable {
    case count(Int)
    /// The program made a folder LAD cannot list, which could hold any number.
    case unreadable

    /// Count what `folder` holds without following links. Counting stops at
    /// the first entry above `ceiling`, so a crowded folder costs at most the
    /// ceiling's entries to count.
    init(of folder: URL, stoppingAbove ceiling: Int = .max) {
        var count = 0, unreadable = false
        let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) { _, error in
            // Without permission, or nested too deeply to name. Anything else
            // is a folder the program removed meanwhile.
            unreadable = [.fileReadNoPermission, .fileReadInvalidFileName].contains((error as? CocoaError)?.code)
            return !unreadable
        }
        while count <= ceiling, items?.nextObject() != nil { count += 1 }
        self = unreadable ? .unreadable : .count(count)
    }
}
