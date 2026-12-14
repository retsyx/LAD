import Foundation
@testable import LAD

/// Preferences of a test's own. Tests running at the same time in separate
/// processes share the standard domain, so a test sets its preferences here
/// and hands them to what it tests.
final class TestPreferences {
    let defaults: UserDefaults
    private let domain = "LADTests-\(UUID().uuidString)"

    /// `codex` is the Codex executable LAD runs for a request.
    init(codex: String? = nil) {
        defaults = UserDefaults(suiteName: domain)!
        if let codex { defaults.set(codex, forKey: CodexExecutable.preferenceKey) }
    }

    func remove() { defaults.removePersistentDomain(forName: domain) }
}
