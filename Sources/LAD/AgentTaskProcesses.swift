import Darwin
import Foundation

/// The commands an agent started for a design task, found by their sandbox.
/// It allows writing to the task's workspace but not beside it, every process
/// a command starts inherits it, and none can leave it. A command that
/// detached itself is found although it outlives the agent.
enum AgentTaskProcesses {
    /// Ends the task's commands, along with any they start meanwhile.
    static func end(in workspace: URL) {
        guard let workspace = realpath(workspace.path) else { return }
        let deadline = SuspendingClock.now + .seconds(2)
        var quiet = 0
        while quiet < 2, .now < deadline {
            let found = running(in: workspace)
            for process in found { kill(process, SIGKILL) }
            quiet = found.isEmpty ? quiet + 1 : 0
        }
    }

    static func running(in workspace: URL) -> [pid_t] {
        realpath(workspace.path).map(running(in:)) ?? []
    }

    private static func running(in workspace: String) -> [pid_t] {
        let parent = (workspace as NSString).deletingLastPathComponent
        return userProcesses().filter {
            check($0) != 0 && check($0, writing: workspace) == 0 && check($0, writing: parent) != 0
        }
    }

    private static func userProcesses() -> [pid_t] {
        let type = UInt32(PROC_UID_ONLY), user = getuid()
        // Room for processes that start between the two calls.
        let count = Int(proc_listpids(type, user, nil, 0)) / MemoryLayout<pid_t>.size + 256
        var processes = [pid_t](repeating: 0, count: count)
        let bytes = proc_listpids(type, user, &processes, Int32(count * MemoryLayout<pid_t>.size))
        return processes.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.size).filter { $0 > 0 && $0 != getpid() }
    }

    private static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: sandbox_check

    /// `int sandbox_check(pid_t, const char *operation, int filter, ...)`. Swift
    /// cannot call a C function with variable arguments. On arm64 those are
    /// passed on the stack, where the ninth fixed argument is.
    private typealias SandboxCheck = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32, Int, Int, Int, Int, Int,
                                                     UnsafePointer<CChar>?) -> Int32
    private static let sandboxCheck: SandboxCheck? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check")
        .map { unsafeBitCast($0, to: SandboxCheck.self) }
    /// Checks a path, without a violation report in the system log.
    private static let pathFilter: Int32 = 1 | 0x4000_0000

    /// Without a path, whether the process is sandboxed at all; otherwise 0
    /// when its sandbox lets it write there.
    private static func check(_ process: pid_t, writing path: String? = nil) -> Int32 {
        guard let sandboxCheck else { return 0 }
        guard let path else { return sandboxCheck(process, nil, 0, 0, 0, 0, 0, 0, nil) }
        return sandboxCheck(process, "file-write-data", pathFilter, 0, 0, 0, 0, 0, path)
    }
}
