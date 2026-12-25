import Foundation

/// Tells a failure that the user ends by signing in to the agent from every
/// other one. The agents have codes for it. This reads what one says only in
/// words: as it ends, or where its release has no code.
enum AgentSignIn {
    /// How Codex and Claude Code put a sign-in that is missing, expired,
    /// revoked or wrong.
    private static let phrases = ["401 unauthorized", "not logged in", "login is required", "sign in again",
                                  "run /login", "codex login", "claude auth login", "failed to authenticate",
                                  "invalid api key", "incorrect api key"]
    /// Where another server, or a proxy, is what refused.
    private static let others = ["mcp", "proxy authentication required"]

    static func isRequired(by text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            let line = line.lowercased()
            return phrases.contains(where: line.contains) && !others.contains(where: line.contains)
        }
    }

    /// The failure of a task that ended with this text and no code.
    static func failure(_ text: String) -> CodexError {
        isRequired(by: text) ? .signInRequired(text) : .failed(text)
    }
}
