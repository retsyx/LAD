import CryptoKit
import Foundation

/// What a design task tells its agent about LAD: the design instructions and
/// the tool definitions. An agent keeps those its session began with until it
/// compacts the session, whatever a later launch gives it, while sessions
/// outlive LAD updates. A session that holds other guidance than this LAD's
/// therefore receives an update with its next request, once.
struct AgentGuidance: Sendable {
    let instructions: String
    let toolDefinitions: URL
    /// Identifies this guidance in a conversation's record.
    let digest: String

    /// `server` is LAD's tool server, which serves the definitions beside it.
    init(instructions: String, server: URL) throws {
        self.instructions = instructions
        toolDefinitions = server.deletingLastPathComponent().appendingPathComponent("agent-tools.json")
        var hash = SHA256()
        for data in [Data(instructions.utf8), try Data(contentsOf: server), try Data(contentsOf: toolDefinitions)] {
            hash.update(data: Data(SHA256.hexDigest(data).utf8))
        }
        digest = hash.finalize().hexString
    }

    private var toolUpdate: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        let path = (try? encoder.encode(toolDefinitions.path)).map { String(decoding: $0, as: UTF8.self) } ?? toolDefinitions.path
        return "LAD's tools may have changed as well. Before you use a LAD tool whose definition you received earlier in this conversation, look it up in the current definitions and follow those.\nCURRENT LAD TOOL DEFINITIONS FILE:\n\(path)"
    }

    /// The update for an agent that adds it to the session as instructions.
    var sessionUpdate: String {
        "CURRENT LAD DESIGN INSTRUCTIONS\nLAD's design instructions may have changed since you received them in this conversation. Those below replace all earlier ones, including rules they no longer contain.\n\n\(toolUpdate)\n\n\(instructions)"
    }

    /// The update for an agent whose system prompt already is the current one.
    var requestUpdate: String {
        "CURRENT LAD DESIGN INSTRUCTIONS\nLAD's design instructions may have changed since your last turn. Those in your system prompt are current and replace anything else this conversation says about working in LAD.\n\n\(toolUpdate)"
    }
}
