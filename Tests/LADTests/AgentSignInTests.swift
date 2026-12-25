import Foundation
import XCTest
@testable import LAD

/// LAD tells the user to sign in when that is what a failure needs, and only
/// then. The failures are those of Codex 0.179.0 and Claude Code 2.1.354.
@MainActor
final class AgentSignInTests: XCTestCase {
    private static let heading = "Configuration and sign-in are required. Complete setup in your installed app or CLI, then try again.\n\n"

    func testCodexTurnsThatNeedASignIn() async throws {
        let url = "url: http://127.0.0.1:49556/v1/responses"
        let failures: [(message: String, code: String, needsSignIn: Bool)] = [
            // Not signed in, a wrong key, and a sign-in that expired or was revoked.
            ("unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, \(url)", #"{"httpConnectionFailed":{"httpStatusCode":401}}"#, true),
            ("unexpected status 401 Unauthorized: Incorrect API key provided: sk-fake., \(url)", #"{"httpConnectionFailed":{"httpStatusCode":401}}"#, true),
            ("Your access token could not be refreshed. Please log out and sign in again.", #""unauthorized""#, true),
            // Codex gave no code of its own up to 0.150.
            ("unexpected status 401 Unauthorized: Missing bearer or basic authentication in header, \(url)", #""other""#, true),
            ("Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again.", "null", true),
            // No subscription, a spent one, limits, access, a proxy and the service.
            ("To use Codex with your ChatGPT plan, upgrade to Plus: https://chatgpt.com/explore/plus.", #""usageLimitExceeded""#, false),
            ("Quota exceeded. Check your plan and billing details.", #""usageLimitExceeded""#, false),
            ("exceeded retry limit, last status: 429 Too Many Requests, request id: 9b1d401c", #"{"responseTooManyFailedAttempts":{"httpStatusCode":429}}"#, false),
            ("unexpected status 403 Forbidden: You have insufficient permissions for this operation. Missing scopes: api.responses.write., \(url)", #"{"httpConnectionFailed":{"httpStatusCode":403}}"#, false),
            ("unexpected status 407 Proxy Authentication Required: <title>407 Proxy Authentication Required</title>please sign in, \(url)", #"{"httpConnectionFailed":{"httpStatusCode":407}}"#, false),
            ("unexpected status 407 Proxy Authentication Required: please sign in, \(url)", #""other""#, false),
            ("stream disconnected before completion: error sending request for url (http://127.0.0.1:40100/v1/responses)", #"{"responseStreamDisconnected":{"httpStatusCode":null}}"#, false),
            ("We’re currently experiencing high demand, which may cause temporary errors.", #""internalServerError""#, false),
            (#"{"error": {"message": "Invalid value at offset 401: authentication block", "type": "invalid_request_error"}}"#, #""other""#, false),
        ]
        for (message, code, needsSignIn) in failures {
            let fixture = try AppServerFixture(onTurn: """
            error = json.loads(\(literal(#"{"message":\#(try json(message)),"codexErrorInfo":\#(code)}"#)))
            note('turn/completed', {'turn': {'id': 'turn-1', 'status': 'failed', 'items': [], 'error': error}})
            """)
            defer { fixture.remove() }
            try await assertFails(.codex, fixture.executable, (needsSignIn ? Self.heading : "") + message)
        }
    }

    func testCodexRequestsThatNeedASignIn() async throws {
        let message = "Your access token could not be refreshed because your refresh token has expired. Please log out and sign in again."
        for (message, data, needsSignIn) in [
            (message, "null", true),
            ("failed to load configuration: cloud settings are not available", #"{"errorCode":"Auth","action":"relogin","statusCode":401}"#, true),
            ("failed to load configuration: cloud settings are not available", #"{"errorCode":"Timeout","action":null}"#, false),
            ("failed to load configuration: unknown field `authentication`, line 401", "null", false),
            ("required MCP servers failed to initialize: lad: 401 Unauthorized", "null", false),
        ] {
            let fixture = try AppServerFixture(onThread: """
            send({'id': rpc['id'], 'error': dict(json.loads(\(literal(#"{"message":\#(try json(message)),"data":\#(data)}"#))), code=-32600)})
            """)
            defer { fixture.remove() }
            try await assertFails(.codex, fixture.executable, (needsSignIn ? Self.heading : "") + message)
        }
    }

    func testClaudeRequestsThatNeedASignIn() async throws {
        let failures: [(message: String, assistant: String, status: String, needsSignIn: Bool)] = [
            ("Not logged in · Please run /login", #"{"error":"authentication_failed","api_error":"no_credential"}"#, "null", true),
            ("Invalid API key · Fix external API key", #"{"error":"authentication_failed"}"#, "401", true),
            ("Failed to authenticate. API Error: 401 OAuth token has expired. Please obtain a new token or refresh your existing token.", #"{"error":"authentication_failed"}"#, "401", true),
            ("Failed to authenticate: OAuth token revoked. Set CLAUDE_CODE_OAUTH_TOKEN to a new token from `claude setup-token`, or unset it and run `claude auth login`.", #"{"error":"authentication_failed","api_error":"token_revoked"}"#, "403", true),
            // Without a code.
            ("Invalid API key · Please run /login", "{}", "null", true),
            ("Claude Code can't use your Claude subscription, usually because your plan has ended or a payment is past due · Pay or renew at https://claude.ai/settings/billing (if you just paid, try again shortly)", #"{"error":"oauth_org_not_allowed"}"#, "403", false),
            ("Credit balance is too low", #"{"error":"billing_error"}"#, "400", false),
            ("API Error: Request rejected (429) · This request would exceed your organization's rate limit", #"{"error":"rate_limit"}"#, "429", false),
            ("API Error: 407 Proxy Authentication Required", #"{"error":"unknown"}"#, "407", false),
            ("API Error: 403 Forbidden", #"{"error":"authentication_failed","api_error":"request_forbidden"}"#, "403", false),
            ("API Error: Connection refused — a firewall or proxy may be blocking it (ECONNREFUSED)", #"{"error":"server_error","api_error":"connection_failed"}"#, "null", false),
            ("API Error: 500 Internal server error. This is a server-side issue. Check your inference gateway (127.0.0.1:40140).", #"{"error":"server_error"}"#, "500", false),
            ("API Error: 400 messages.401: authentication block, sign in", #"{"error":"unknown"}"#, "400", false),
        ]
        for (message, assistant, status, needsSignIn) in failures {
            let fixture = try FakeClaude(scenario: """
            text = json.loads(\(literal(try json(message))))
            send(dict(json.loads(\(literal(assistant))), type='assistant', uuid=str(uuid.uuid4()), message={'content': [{'type': 'text', 'text': text}]}))
            send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': text, 'num_turns': 1, 'api_error_status': json.loads('\(status)')})
            """)
            defer { fixture.remove() }
            try await assertFails(.claude, fixture.executable, (needsSignIn ? Self.heading : "") + message)
        }
    }

    /// A sign-in that Claude Code renewed itself is not why its request failed.
    func testAFailureAfterARenewedSignInIsReportedAsItself() async throws {
        let fixture = try FakeClaude(scenario: """
        def say(text, **error): send(dict(error, type='assistant', uuid=str(uuid.uuid4()), message={'content': [{'type': 'text', 'text': text}]}))
        say('Failed to authenticate.', error='authentication_failed')
        say('Credit balance is too low', error='billing_error')
        send({'type': 'result', 'subtype': 'success', 'is_error': True, 'result': 'Credit balance is too low', 'num_turns': 1, 'api_error_status': 400})
        """)
        defer { fixture.remove() }
        try await assertFails(.claude, fixture.executable, "Credit balance is too low")
    }

    /// What an agent wrote before it ended says so only in words.
    func testAgentsThatEndForWantOfASignIn() async throws {
        let outputs: [(String, Bool)] = [
            ("Not logged in. Run `codex login` first.", true),
            ("ERROR: 401 Unauthorized: sign in again", true),
            ("Invalid API key · Please run /login", true),
            ("ChatGPT login is required, but an API key is currently being used. Logging out.", true),
            ("The disk is full at block 401.", false),
            ("Failed to load the authentication helper.", false),
            ("407 Proxy Authentication Required: sign in to the network", false),
            ("2026-12-24T19:50:12Z ERROR rmcp::client: MCP server `tracker` answered 401 Unauthorized\nThe disk is full.", false),
        ]
        for vendor in AgentVendor.allCases {
            for (output, needsSignIn) in outputs {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LAD-SignIn-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let executable = directory.appendingPathComponent(vendor.rawValue)
                try Data("""
                #!/usr/bin/python3
                import json, sys
                sys.stderr.write(json.loads(\(literal(try json(output)))) + '\\n'); sys.exit(1)
                """.utf8).write(to: executable)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
                try await assertFails(vendor, executable, (needsSignIn ? Self.heading : "") + "The design task exited with status 1.\n\n\(output)\n")
            }
        }
    }

    private func json(_ text: String) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(text), as: UTF8.self)
    }

    /// JSON as a Python string.
    private func literal(_ json: String) -> String {
        "'" + json.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    private func assertFails(_ vendor: AgentVendor, _ executable: URL, _ text: String, line: UInt = #line) async throws {
        let service = CodexService(sessions: nil)
        defer { service.endConversation() }
        do {
            _ = try await service.generate(vendor: vendor, prompt: "Make a box", current: nil, history: [], executable: executable.path,
                                           model: "", onProgress: { _ in }, python: "/usr/bin/true")
            XCTFail("The request must fail: \(text)", line: line)
        } catch { XCTAssertEqual(error.localizedDescription, text, line: line) }
    }
}
