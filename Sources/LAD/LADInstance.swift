import AppKit

/// One LAD runs at a time for a macOS user, however it is started, as another
/// would clean the caches the first one uses. It instead hands over the
/// designs it was started with, and quits.
///
/// The system releases the running LAD's lock with its process, however that
/// ends. Its port takes designs, and exists only while LAD can open them: not
/// before it has launched, nor while it quits.
@MainActor
final class LADInstance {
    static let shared = LADInstance(lock: lockURL, port: "studio.lad.cad.projects")

    /// In the user's folder on this Mac, which macOS doesn't clean. A home
    /// folder can be on a server, and in use on several Macs.
    private static var lockURL: URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        confstr(_CS_DARWIN_USER_DIR, &path, path.count)
        return URL(fileURLWithPath: String(cString: path), isDirectory: true).appendingPathComponent("studio.lad.cad.lock")
    }

    private let lock: URL
    private let portName: CFString
    /// Open for as long as the process runs.
    private(set) var lockDescriptor: Int32 = -1
    private var port: CFMessagePort?
    private var open: ([URL]) -> Void = { _ in }

    init(lock: URL, port: String) {
        self.lock = lock
        portName = port as CFString
    }

    /// Returns whether this process is the one LAD; if not, the other takes
    /// designs. One that is still launching or already quitting is waited for:
    /// it can fail to launch, and the user can cancel quitting.
    func claim() -> Bool {
        while true {
            lockDescriptor = Darwin.open(lock.path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            let isHeld = lockDescriptor < 0 && errno == EWOULDBLOCK
            if lockDescriptor >= 0 {
                ftruncate(lockDescriptor, 0)
                try? FileHandle(fileDescriptor: lockDescriptor).write(contentsOf: Data(String(getpid()).utf8))
                return true
            }
            if CFMessagePortCreateRemote(nil, portName) != nil { return false }
            // LAD also runs where it can't have a lock.
            if !isHeld { return true }
            usleep(50_000)
        }
    }

    /// The LAD that has the lock, which it notes its process in.
    var runningApplication: NSRunningApplication? {
        (try? String(contentsOf: lock, encoding: .utf8)).flatMap { pid_t($0) }.flatMap(NSRunningApplication.init(processIdentifier:))
    }

    /// Takes the designs that other LADs are started with, none if one was
    /// started without any.
    func receiveProjects(open: @escaping ([URL]) -> Void) {
        self.open = open
        var context = CFMessagePortContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        port = CFMessagePortCreateLocal(nil, portName, { _, _, data, info in
            guard let info, let data, let paths = try? JSONDecoder().decode([String].self, from: data as Data) else { return nil }
            MainActor.assumeIsolated {
                Unmanaged<LADInstance>.fromOpaque(info).takeUnretainedValue().open(paths.map { URL(fileURLWithPath: $0) })
            }
            return nil
        }, &context, nil)
        guard let port else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    func stopReceivingProjects() {
        if let port { CFMessagePortInvalidate(port) }
        port = nil
    }

    /// Returns whether the running LAD has the designs. A busy one opens them
    /// once it can.
    func sendProjects(_ projects: [URL], timeout: TimeInterval = 5) -> Bool {
        guard let port = CFMessagePortCreateRemote(nil, portName),
              let data = try? JSONEncoder().encode(projects.map(\.path)) else { return false }
        let result = CFMessagePortSendRequest(port, 0, data as CFData, timeout, timeout, CFRunLoopMode.defaultMode.rawValue, nil)
        return result == kCFMessagePortSuccess || result == kCFMessagePortReceiveTimeout
    }
}

/// What a LAD does while another one runs. macOS tells only an application
/// which files it was started with, so it is one, without any windows.
@MainActor
final class LADHandover: NSObject, NSApplicationDelegate {
    private enum Stage { case launching, launched, startingAgain, delivered }

    private let instance: LADInstance
    private var projects: [URL] = []
    private var stage = Stage.launching

    private init(to instance: LADInstance) { self.instance = instance }

    static func run(to instance: LADInstance) {
        // Leaves the running LAD's saved windows alone.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        let handover = LADHandover(to: instance)
        NSApplication.shared.delegate = handover
        withExtendedLifetime(handover) { NSApp.run() }
    }

    /// The files LAD was started with arrive before it finishes launching.
    func application(_ application: NSApplication, open urls: [URL]) {
        if stage == .delivered { _ = instance.sendProjects(urls) } else { projects += urls }
    }

    /// Only the active application can put another in front. Started in the
    /// background, this one doesn't become active.
    func applicationDidFinishLaunching(_ notification: Notification) {
        stage = .launched
        NSApp.activate(ignoringOtherApps: true)
        if NSApp.isActive { handOver() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.handOver() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { handOver() }

    private func handOver() {
        guard stage == .launched else { return }
        guard instance.sendProjects(projects) else { return startAgain() }
        stage = .delivered
        guard NSApp.isActive, let running = instance.runningApplication else { exit(0) }
        NSApp.yieldActivation(to: running)
        running.activate(from: .current)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
    }

    func applicationDidResignActive(_ notification: Notification) { if stage == .delivered { exit(0) } }

    /// The running LAD ended or began to quit since. A new process can wait
    /// for that and then run.
    private func startAgain() {
        stage = .startingAgain
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { _, _ in exit(0) }
        let application = Bundle.main.bundleURL
        if projects.isEmpty {
            NSWorkspace.shared.openApplication(at: application, configuration: configuration, completionHandler: finish)
        } else {
            NSWorkspace.shared.open(projects, withApplicationAt: application, configuration: configuration, completionHandler: finish)
        }
    }
}
