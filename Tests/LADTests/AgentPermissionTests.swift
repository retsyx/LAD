import AppKit
import Foundation
import XCTest
@testable import LAD

@MainActor
final class AgentPermissionTests: XCTestCase {
    func testADesignAsksUntilChosenOtherwiseAndItsChoiceIsKeptOnThisMac() throws {
        let fixture = PermissionFixture()
        XCTAssertEqual(fixture.choice, .ask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.record.path))
        fixture.choice = .alwaysDeny
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .alwaysDeny)
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.record.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        fixture.choice = .ask
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.record.path), "Asking each time needs no record.")
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .ask)
    }

    func testAMissingUnreadableOrUnknownRecordAsks() throws {
        let fixture = PermissionFixture(), manager = FileManager.default
        fixture.choice = .alwaysAllow
        let saved = try Data(contentsOf: fixture.record)
        let entry = try XCTUnwrap((JSONSerialization.jsonObject(with: saved) as? [[String: Any]])?.first)
        func choice(_ record: Any) throws -> AgentPermissionPolicy {
            try JSONSerialization.data(withJSONObject: record).write(to: fixture.record)
            return fixture.reopened().choice(for: fixture.project)
        }
        XCTAssertEqual(try choice([entry]), .alwaysAllow)
        XCTAssertEqual(try choice([entry.merging(["choice": "unknown"]) { $1 }]), .ask)
        XCTAssertEqual(try choice([["choice": "alwaysAllow"]]), .ask)
        XCTAssertEqual(try choice(["choice": "alwaysAllow"]), .ask)
        // What cannot be read takes nothing else with it.
        XCTAssertEqual(try choice([entry.merging(["choice": "unknown"]) { $1 }, "text", 1, entry]), .alwaysAllow)
        for data in [Data(), Data("[{".utf8), saved.prefix(saved.count / 2)] {
            try data.write(to: fixture.record)
            XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .ask)
        }
        try saved.write(to: fixture.record)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.record.path)
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .ask)
        try manager.removeItem(at: fixture.record)
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .ask)
    }

    func testAChoiceThatCannotBeRecordedDoesNotLeaveAnOlderOne() throws {
        let fixture = PermissionFixture(), manager = FileManager.default
        fixture.choice = .alwaysAllow
        // A folder in the record's place cannot be written over.
        try manager.removeItem(at: fixture.record)
        try manager.createDirectory(at: fixture.record.appendingPathComponent("inside"), withIntermediateDirectories: true)
        fixture.choice = .alwaysDeny
        XCTAssertEqual(fixture.choice, .alwaysDeny, "The open design keeps the choice.")
        XCTAssertFalse(manager.fileExists(atPath: fixture.record.path))
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .ask)
    }

    func testAlwaysPoliciesReturnWithoutPresenting() async throws {
        let fixture = PermissionFixture()
        for policy in [AgentPermissionPolicy.alwaysAllow, .alwaysDeny] {
            fixture.choice = policy
            let decision = try await fixture.request(operation: "Example operation", reason: "Needed for the request", window: nil)
            XCTAssertEqual(decision, AgentPermissionDecision(allowed: policy == .alwaysAllow, source: .policy, rememberedPolicy: policy))
        }
        XCTAssertTrue(fixture.presenter.prompts.isEmpty)
    }

    func testFourUserChoicesHaveCorrectScopeAndPersistence() async throws {
        for allowed in [false, true] {
            for remember in [false, true] {
                let fixture = PermissionFixture()
                let task = Task { try await fixture.request(operation: "Example operation", reason: "Needed for the request", window: nil) }
                defer { task.cancel() }
                try await waitUntil { fixture.presenter.prompts.count == 1 }
                fixture.presenter.respond(at: 0, .decision(allowed: allowed, remember: remember))
                let decision = try await task.value
                let remembered: AgentPermissionPolicy? = remember ? (allowed ? .alwaysAllow : .alwaysDeny) : nil
                XCTAssertEqual(decision, AgentPermissionDecision(allowed: allowed, source: .user, rememberedPolicy: remembered))
                XCTAssertEqual(fixture.choice, remembered ?? .ask)
                XCTAssertEqual(fixture.reopened().choice(for: fixture.project), remembered ?? .ask)
                XCTAssertEqual(fixture.presenter.dismissed, [0])
            }
        }
    }

    func testRequestsArePresentedOneAtATimeInSubmissionOrder() async throws {
        let fixture = PermissionFixture()
        let first = Task { try await fixture.request(operation: "First", reason: "First reason", window: nil) }
        defer { first.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        let second = Task { try await fixture.request(operation: "Second", reason: "Second reason", window: nil) }
        defer { second.cancel() }
        await Task.yield()
        XCTAssertEqual(fixture.presenter.prompts.map(\.operation), ["First"])
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: false))
        try await waitUntil { fixture.presenter.prompts.count == 2 }
        XCTAssertEqual(fixture.presenter.prompts.map(\.operation), ["First", "Second"])
        fixture.presenter.respond(at: 1, .decision(allowed: false, remember: false))
        let decisions = try await [first.value, second.value]
        XCTAssertEqual(decisions.map(\.allowed), [true, false])
        XCTAssertEqual(fixture.presenter.maximumActive, 1)
    }

    func testPolicyChangesResolveEveryPendingRequestAndIgnoreOldRememberCallback() async throws {
        let fixture = PermissionFixture()
        let first = Task { try await fixture.request(operation: "First", reason: "First reason", window: nil) }
        defer { first.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        let second = Task { try await fixture.request(operation: "Second", reason: "Second reason", window: nil) }
        defer { second.cancel() }
        await Task.yield()
        fixture.choice = .alwaysDeny
        let decisions = try await [first.value, second.value]
        XCTAssertEqual(decisions, Array(repeating: AgentPermissionDecision(allowed: false, source: .policy, rememberedPolicy: .alwaysDeny), count: 2))
        XCTAssertEqual(fixture.presenter.prompts.count, 1)
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: true))
        XCTAssertEqual(fixture.choice, .alwaysDeny)
        XCTAssertEqual(fixture.reopened().choice(for: fixture.project), .alwaysDeny)
    }

    func testCancelActiveRequestAdvancesQueueAndLateResponseCannotGrant() async throws {
        let fixture = PermissionFixture()
        let first = Task { try await fixture.request(operation: "First", reason: "First reason", window: nil) }
        defer { first.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        let second = Task { try await fixture.request(operation: "Second", reason: "Second reason", window: nil) }
        defer { second.cancel() }
        await Task.yield()
        first.cancel()
        try await assertCancelled(first)
        try await waitUntil { fixture.presenter.prompts.count == 2 }
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: true))
        XCTAssertEqual(fixture.choice, .ask)
        fixture.presenter.respond(at: 1, .decision(allowed: false, remember: false))
        let decision = try await second.value
        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(fixture.presenter.dismissed, [0, 1])
    }

    func testCancelQueuedRequestDoesNotDismissAnotherDesignsPrompt() async throws {
        let fixture = PermissionFixture()
        let first = Task { try await fixture.request(operation: "First", reason: "First reason", window: nil) }
        defer { first.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        let second = Task { try await fixture.request(operation: "Second", reason: "Second reason", window: nil) }
        await Task.yield()
        second.cancel()
        try await assertCancelled(second)
        XCTAssertTrue(fixture.presenter.dismissed.isEmpty)
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: false))
        let decision = try await first.value
        XCTAssertTrue(decision.allowed)
        XCTAssertEqual(fixture.presenter.prompts.count, 1)
    }

    func testAlreadyCanceledRequestsNeverPresentOrUseAnAlwaysAllowPolicy() async throws {
        let fixture = PermissionFixture()
        for policy in [AgentPermissionPolicy.ask, .alwaysAllow, .alwaysDeny] {
            fixture.choice = policy
            let task = Task { try await fixture.request(operation: "Canceled", reason: "Reason", window: nil) }
            task.cancel()
            try await assertCancelled(task)
        }
        XCTAssertTrue(fixture.presenter.prompts.isEmpty)
    }

    func testCancellationWinsAgainstAnImmediateSettingsPolicyChange() async throws {
        let fixture = PermissionFixture()
        let task = Task { try await fixture.request(operation: "Canceled", reason: "Reason", window: nil) }
        defer { task.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        task.cancel()
        fixture.choice = .alwaysAllow
        try await assertCancelled(task)
        XCTAssertEqual(fixture.presenter.dismissed, [0])
        fixture.presenter.respond(at: 0, .decision(allowed: false, remember: true))
        XCTAssertEqual(fixture.choice, .alwaysAllow)
    }

    func testOwnerClosingCancelsOnlyItsRequestsAndDoesNotBorrowAnotherWindow() async throws {
        _ = NSApplication.shared
        let fixture = PermissionFixture()
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { owner.close(); other.close() }
        let first = Task { try await fixture.request(operation: "First", reason: "First reason", window: owner) }
        defer { first.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        XCTAssertTrue(fixture.presenter.prompts[0].window === owner)
        let sameOwner = Task { try await fixture.request(operation: "Same owner", reason: "Queued reason", window: owner) }
        defer { sameOwner.cancel() }
        await Task.yield()
        let second = Task { try await fixture.request(operation: "Second", reason: "Second reason", window: other) }
        defer { second.cancel() }
        await Task.yield()
        owner.close()
        try await assertCancelled(first)
        try await assertCancelled(sameOwner)
        try await waitUntil { fixture.presenter.prompts.count == 2 }
        XCTAssertEqual(fixture.presenter.prompts.map(\.operation), ["First", "Second"])
        XCTAssertTrue(fixture.presenter.prompts[1].window === other)
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: true))
        XCTAssertEqual(fixture.choice, .ask)
        fixture.presenter.respond(at: 1, .decision(allowed: false, remember: false))
        _ = try await second.value
    }

    func testSynchronousPresentationAndCancellationCannotLeaveAStaleTokenOrPolicy() async throws {
        let fixture = PermissionFixture()
        fixture.presenter.onPresent = { _, completion in completion(.decision(allowed: false, remember: false)) }
        for _ in 0..<2 {
            let decision = try await fixture.request(operation: "Immediate", reason: "Immediate reason", window: nil)
            XCTAssertFalse(decision.allowed)
        }
        XCTAssertEqual(fixture.presenter.dismissed, [0, 1])
        var running: Task<AgentPermissionDecision, Error>?
        fixture.presenter.onPresent = { _, completion in
            running?.cancel()
            completion(.decision(allowed: true, remember: true))
        }
        running = Task { try await fixture.request(operation: "Canceled", reason: "Canceled reason", window: nil) }
        defer { running?.cancel(); fixture.presenter.onPresent = nil }
        try await assertCancelled(try XCTUnwrap(running))
        XCTAssertEqual(fixture.choice, .ask)
    }

    func testInvalidRequestsAndDismissalNeverRememberADecision() async throws {
        let fixture = PermissionFixture()
        for operation in ["", String(repeating: "a", count: 8_193), "invalid\0operation"] {
            do {
                _ = try await fixture.request(operation: operation, reason: "Reason", window: nil)
                XCTFail("An invalid request must not be presented")
            } catch { XCTAssertFalse(error is CancellationError) }
        }
        XCTAssertTrue(fixture.presenter.prompts.isEmpty)
        let request = Task { try await fixture.request(operation: "Example", reason: "Reason", window: nil) }
        defer { request.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        fixture.presenter.respond(at: 0, .cancelled)
        try await assertCancelled(request)
        XCTAssertEqual(fixture.choice, .ask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.record.path))
    }

    func testEachDesignHasItsOwnChoiceAndWindowsOnItsFileShareIt() {
        let fixture = PermissionFixture(), id = UUID()
        let first = fixture.window(PermissionFixture.file("Bracket", id)), second = fixture.window(PermissionFixture.file("Bracket", id))
        // A copy beside it, and a design that took the file's place.
        let copy = fixture.window(PermissionFixture.file("Bracket copy", id)), replaced = fixture.window(PermissionFixture.file("Bracket"))
        fixture.controller.choose(.alwaysAllow, for: first)
        XCTAssertEqual([first, second, copy, replaced, fixture.project].map(fixture.controller.choice(for:)), [.alwaysAllow, .alwaysAllow, .ask, .ask, .ask])
        XCTAssertEqual(fixture.reopened().choice(for: first), .alwaysAllow)
        fixture.controller.choose(.ask, for: second)
        XCTAssertEqual(fixture.controller.choice(for: first), .ask)
        XCTAssertFalse(fixture.controller.canReset)
    }

    func testAChoiceFollowsItsFileButNotToAnotherDesign() {
        let fixture = PermissionFixture(), id = UUID(), other = PermissionFixture.file("Other")
        let unsaved = fixture.window(nil)
        fixture.controller.choose(.alwaysAllow, for: unsaved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.record.path), "A design without a file has nothing to record.")
        fixture.controller.follow(PermissionFixture.file("New", id), for: unsaved)
        XCTAssertEqual(fixture.controller.choice(for: unsaved), .alwaysAllow)
        // Renamed, with a second window that hears of it later.
        let second = fixture.window(PermissionFixture.file("New", id))
        fixture.controller.follow(PermissionFixture.file("Renamed", id), for: unsaved)
        fixture.controller.follow(PermissionFixture.file("Renamed", id), for: second)
        XCTAssertEqual([unsaved, second].map(fixture.controller.choice(for:)), [.alwaysAllow, .alwaysAllow])
        XCTAssertEqual(fixture.reopened().choice(for: fixture.window(PermissionFixture.file("New", id))), .ask, "The former name keeps nothing.")
        // The window goes on with another design, which has its own choice.
        fixture.controller.choices[other] = .alwaysDeny
        fixture.controller.follow(other, for: unsaved)
        XCTAssertEqual(fixture.controller.choice(for: unsaved), .alwaysDeny)
        XCTAssertEqual(fixture.controller.choice(for: second), .alwaysAllow)
        // Another design saved over the file has not been asked about.
        fixture.controller.forget(PermissionFixture.file("Renamed", id))
        XCTAssertEqual(fixture.controller.choice(for: second), .ask)
        XCTAssertEqual(fixture.controller.choice(for: unsaved), .alwaysDeny)
    }

    func testResetReachesOpenClosedAndUnsavedDesignsAndIsOffWithoutAny() {
        let fixture = PermissionFixture(), closed = PermissionFixture.file("Closed")
        XCTAssertFalse(fixture.controller.canReset)
        fixture.controller.choices[closed] = .alwaysAllow
        XCTAssertTrue(fixture.controller.canReset)
        fixture.choice = .alwaysDeny
        let unsaved = fixture.window(nil)
        fixture.controller.choose(.alwaysAllow, for: unsaved)
        fixture.controller.resetAll()
        XCTAssertFalse(fixture.controller.canReset)
        XCTAssertEqual([fixture.choice, fixture.controller.choice(for: unsaved), fixture.controller.choices[closed], fixture.reopened().choices[closed]],
                       [.ask, .ask, .ask, .ask])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.record.path))
        // An unsaved design's choice ends with it.
        autoreleasepool {
            let closing = fixture.window(nil)
            fixture.controller.choose(.alwaysAllow, for: closing)
            XCTAssertTrue(fixture.controller.canReset)
        }
        XCTAssertFalse(fixture.controller.canReset)
    }

    func testAChoiceAnswersOnlyItsDesignsWaitingRequests() async throws {
        let fixture = PermissionFixture(), other = fixture.window(PermissionFixture.file("Other"))
        // The other design's question shows, and this one's wait behind it.
        let shown = Task { try await fixture.request(operation: "Other", reason: "Reason", of: other, window: nil) }
        defer { shown.cancel() }
        try await waitUntil { fixture.presenter.prompts.count == 1 }
        let mine = (1...2).map { number in Task { try await fixture.request(operation: "Mine \(number)", reason: "Reason", window: nil) } }
        defer { mine.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(20))
        fixture.choice = .alwaysAllow
        for request in mine {
            let decision = try await request.value
            XCTAssertEqual(decision, AgentPermissionDecision(allowed: true, source: .policy, rememberedPolicy: .alwaysAllow))
        }
        XCTAssertEqual(fixture.presenter.prompts.map(\.operation), ["Other"])
        XCTAssertEqual(fixture.presenter.dismissed, [])

        // Back to asking, a request waits, and the reset leaves both waiting.
        fixture.choice = .ask
        let waiting = Task { try await fixture.request(operation: "Mine 3", reason: "Reason", window: nil) }
        defer { waiting.cancel() }
        try await Task.sleep(for: .milliseconds(20))
        fixture.controller.resetAll()
        fixture.choice = .alwaysDeny
        fixture.choice = .ask
        let denied = try await waiting.value
        XCTAssertFalse(denied.allowed)
        XCTAssertEqual(fixture.presenter.dismissed, [])
        fixture.presenter.respond(at: 0, .decision(allowed: true, remember: true))
        let decision = try await shown.value
        XCTAssertTrue(decision.allowed)
        XCTAssertEqual(fixture.choice, .ask, "The answer is remembered for the design that asked.")
        XCTAssertEqual(fixture.controller.choice(for: other), .alwaysAllow)
    }

    func testAChoiceThatNoLongerAllowsEndsTheAccessOfItsDesignsTasks() async throws {
        let id = UUID()
        // Whatever the design's choice was, whichever window changes it.
        for (allowedBy, change) in [(AgentPermissionPolicy.alwaysAllow, AgentPermissionPolicy.ask), (.alwaysAllow, .alwaysDeny), (.ask, .alwaysDeny), (.ask, .ask)] {
            let fixture = PermissionFixture()
            let first = fixture.window(PermissionFixture.file("Bracket", id)), second = fixture.window(PermissionFixture.file("Bracket", id))
            var log: [String] = []
            func ask(_ name: String, _ project: AgentPermissionProject, answer: Bool = true, task: UUID = UUID()) async throws {
                let access = AgentPermissionAccess(task: task, grant: { log.append("+\(name)") }, revoke: { log.append("-\(name)") })
                let shown = fixture.presenter.prompts.count
                let asked = Task { try await fixture.request(operation: name, reason: "Reason", of: project, access: access, window: nil) }
                if fixture.controller.choice(for: project) == .ask {
                    try await waitUntil { fixture.presenter.prompts.count == shown + 1 }
                    fixture.presenter.respond(at: shown, .decision(allowed: answer, remember: false))
                }
                _ = try await asked.value
            }
            fixture.controller.choose(allowedBy, for: first)
            let finished = UUID()
            try await ask("first", first)
            try await ask("second", second)
            try await ask("finished", first, task: finished)
            try await ask("other", fixture.project)
            if allowedBy == .ask { try await ask("denied", first, answer: false) }
            fixture.controller.endAccess(of: finished)
            XCTAssertEqual(log, ["+first", "+second", "+finished", "+other"])
            log = []
            if change == .ask, allowedBy == .ask {
                // There is no other choice to make, so everything is reset.
                XCTAssertTrue(fixture.controller.canReset)
                fixture.controller.resetAll()
                XCTAssertEqual(Set(log), ["-first", "-second", "-other"])
                XCTAssertFalse(fixture.controller.canReset)
            } else {
                fixture.controller.choose(change, for: second)
                XCTAssertEqual(Set(log), ["-first", "-second"])
            }
            // Nothing ends twice.
            log = []
            fixture.controller.choose(.alwaysAllow, for: first)
            XCTAssertEqual(log, [])
            fixture.controller.choose(.ask, for: first)
            XCTAssertEqual(log, [])
        }
    }

    func testRememberingADenialEndsTheAccessOfEarlierAnswers() async throws {
        let fixture = PermissionFixture()
        var log: [String] = []
        let access = AgentPermissionAccess(task: UUID(), grant: { log.append("grant") }, revoke: { log.append("revoke") })
        for (index, response) in [(true, false), (false, false), (false, true)].enumerated() {
            let asked = Task { try await fixture.request(operation: "Operation", reason: "Reason", access: access, window: nil) }
            try await waitUntil { fixture.presenter.prompts.count == index + 1 }
            fixture.presenter.respond(at: index, .decision(allowed: response.0, remember: response.1))
            _ = try await asked.value
            // A denial by itself is about its own operation.
            XCTAssertEqual(log, index < 2 ? ["grant"] : ["grant", "revoke"])
        }
        XCTAssertEqual(fixture.choice, .alwaysDeny)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The permission controller did not reach the expected state")
        throw CancellationError()
    }

    private func assertCancelled(_ task: Task<AgentPermissionDecision, Error>) async throws {
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }
}

@MainActor
private final class PermissionFixture {
    let record = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/LAD/permissions.json")
    let presenter = PermissionTestPresenter()
    let controller: AgentPermissionController
    /// An open design with a file.
    let project: AgentPermissionProject
    var choice: AgentPermissionPolicy {
        get { controller.choice(for: project) }
        set { controller.choose(newValue, for: project) }
    }

    init() {
        controller = AgentPermissionController(choices: AgentPermissionChoices(url: record), presenter: presenter)
        project = AgentPermissionProject()
        controller.follow(Self.file("Bracket"), for: project)
    }

    static func file(_ name: String, _ projectID: UUID = UUID()) -> AgentConversationKey {
        AgentConversationKey(path: "/Designs/\(name).lad", projectID: projectID)
    }

    /// Another open window with this file, or without one.
    func window(_ file: AgentConversationKey?) -> AgentPermissionProject {
        let project = AgentPermissionProject()
        controller.follow(file, for: project)
        return project
    }

    /// As LAD's next launch reads the record.
    func reopened() -> AgentPermissionController {
        AgentPermissionController(choices: AgentPermissionChoices(url: record), presenter: presenter)
    }

    func request(operation: String, reason: String, of project: AgentPermissionProject? = nil, access: AgentPermissionAccess? = nil,
                 window: NSWindow?) async throws -> AgentPermissionDecision {
        try await controller.request(operation: operation, reason: reason, project: project ?? self.project, access: access, window: window)
    }
}

@MainActor
private final class PermissionTestPresenter: AgentPermissionPresenting {
    var prompts: [AgentPermissionPrompt] = []
    var completions: [@MainActor (AgentPermissionPromptResponse) -> Void] = []
    var dismissed: [Int] = []
    var maximumActive = 0
    private var active: Set<Int> = []
    var onPresent: (@MainActor (AgentPermissionPrompt, @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> Void)?

    func present(_ prompt: AgentPermissionPrompt,
                 completion: @escaping @MainActor (AgentPermissionPromptResponse) -> Void) -> AgentPermissionPresentation {
        let index = prompts.count
        prompts.append(prompt)
        completions.append(completion)
        active.insert(index)
        maximumActive = max(maximumActive, active.count)
        onPresent?(prompt, completion)
        return AgentPermissionPresentation { [weak self] in
            self?.active.remove(index)
            self?.dismissed.append(index)
        }
    }

    func respond(at index: Int, _ response: AgentPermissionPromptResponse) { completions[index](response) }
}
