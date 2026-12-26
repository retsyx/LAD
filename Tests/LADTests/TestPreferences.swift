import Foundation
@testable import LAD

/// Preferences of a test's own. Tests running at the same time in separate
/// processes share the standard domain, so a test sets its preferences here
/// and hands them to what it tests.
final class TestPreferences {
    let defaults: UserDefaults = MemoryDefaults()

    /// `codex` is the Codex executable LAD runs for a request.
    init(codex: String? = nil) {
        if let codex { defaults.set(codex, forKey: CodexExecutable.preferenceKey) }
    }
}

extension ProjectWindowSession {
    /// A session whose design has preferences of its own.
    convenience init() { self.init(state: AppState(defaults: TestPreferences().defaults)) }
}

/// Keeps preferences in memory. A domain of a test's own would leave a file in
/// the user's Library for good: removing the domain only empties the file, and
/// the system can write a deleted one again later. The other accessors go
/// through these.
private final class MemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }

    override func set(_ value: Any?, forKey key: String) {
        // The system's preferences raise an exception for anything else.
        if let value { precondition(PropertyListSerialization.propertyList(value, isValidFor: .binary), "“\(key)” can't be saved in preferences") }
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
}
