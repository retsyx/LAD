import AppKit

/// The screen, for tests that show windows on it. Each such test activates its
/// own process and makes its windows key, so tests running at the same time in
/// separate processes take turns: a test that shows windows first waits until
/// no other test process holds the screen, then holds it until its process ends.
enum TestScreen {
    static func hold() { _ = held }

    private static let held: Int32 = {
        // The user's folder: the file manager's is this process's own.
        let path = NSTemporaryDirectory() + "LADTests-screen.lock"
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        precondition(descriptor >= 0, "Cannot open \(path): \(String(cString: strerror(errno)))")
        while flock(descriptor, LOCK_EX) != 0 {
            precondition(errno == EINTR, "Cannot lock \(path): \(String(cString: strerror(errno)))")
        }
        return descriptor
    }()
}

/// Keeps its size on a smaller screen, where a window is otherwise shortened to fit.
class FixedSizeWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Is key even while the test application is not active, which depends on the Mac.
final class KeyWindow: FixedSizeWindow {
    override var isKeyWindow: Bool { true }
}
