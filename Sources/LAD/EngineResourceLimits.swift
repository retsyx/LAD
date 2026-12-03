import Darwin
import Foundation

/// Ceilings that stop a sandboxed program before it exhausts the Mac's disk or
/// memory. The engine's time limit bounds its CPU.
struct EngineResourceLimits: Sendable, Equatable {
    /// Bytes a program may add to the files LAD staged in its build folder:
    /// its native solid, STEP, preview, logs and scratch files.
    var outputBytes: Int
    /// Files and folders it may add there.
    var outputEntries: Int
    /// Its process's physical memory footprint.
    var memoryBytes: UInt64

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

    /// The physical memory footprint of process `pid`, if it is still running.
    static func memoryFootprint(of pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? info.ri_phys_footprint : nil
    }
}

/// The total file bytes and the files and folders a build folder holds.
struct EngineOutputUsage: Sendable, Equatable {
    var bytes = 0
    var entries = 0

    init(bytes: Int, entries: Int) {
        self.bytes = bytes; self.entries = entries
    }

    /// Measure `folder` without following links. Counting stops once either
    /// total exceeds `ceiling`, so a crowded folder costs at most the
    /// ceiling's entries to measure.
    init(of folder: URL, stoppingAbove ceiling: EngineOutputUsage? = nil) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                         errorHandler: { _, _ in true }) else { return }
        for case let item as URL in items {
            entries += 1
            if let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true {
                bytes += values.fileSize ?? 0
            }
            if let ceiling, bytes > ceiling.bytes || entries > ceiling.entries { return }
        }
    }
}
