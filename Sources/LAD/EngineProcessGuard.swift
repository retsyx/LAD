import Darwin
import Foundation

/// Ends an engine process with LAD, however LAD ends.
///
/// The process may run a design's program, which can ignore signals, stop
/// threads or stay in one native call, so nothing inside it is relied on. A
/// shell starts it and first leaves a watcher behind, outside the sandbox and
/// beyond the program's reach, which waits on a pipe only LAD holds open. When
/// LAD quits, crashes or is force-quit, macOS closes the pipe and the watcher
/// kills the process. The shell itself becomes the process, so LAD launches,
/// measures, signals and reaps it as if it had started it directly.
final class EngineProcessGuard: @unchecked Sendable {
    private let pipe = Pipe()

    /// $1 is the log for stderr, which carries the pipe until the shell opens
    /// it; the rest is the command. No watcher, no process: a shell that cannot
    /// fork exits. The watcher is the process's child until the process ends,
    /// which a new shell in its place sees as $PPID, so it never kills another
    /// process that was given the same ID.
    private static let script = """
    exec 3<&2 2>>"$1" || exit 1
    shift
    (
        trap '' HUP INT QUIT TERM
        read -r closed <&3
        exec /bin/sh -c '[ $PPID -ne $1 ] || kill -KILL $1' sh $$
    ) </dev/null >/dev/null 2>&1 &
    exec "$@" 3<&-
    """

    /// Have `process` run `executable`, appending its stderr to `log`.
    init(_ process: Process, executable: URL, arguments: [String], log: URL) {
        // No other process LAD starts may hold the pipe open.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.script, "sh", log.path, executable.path] + arguments
        process.standardError = pipe.fileHandleForReading
    }

    /// Kill the process if it still runs, and let the watcher leave.
    func end() { try? pipe.fileHandleForWriting.close() }
}
