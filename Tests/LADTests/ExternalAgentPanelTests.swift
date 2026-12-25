import AppKit
import XCTest
@testable import LAD

/// An external agent asks for a design while the user works in another app.
@MainActor
final class ExternalAgentPanelTests: XCTestCase {
    func testTheDockSaysThatLADWaitsUntilTheOpenPanelCloses() async throws {
        let fixture = try PanelFixture()
        defer { fixture.close() }
        // The user picks nothing.
        let asked = fixture.open()
        let panel = try await fixture.shownPanel()
        XCTAssertEqual(fixture.dock.requested, 1)
        XCTAssertEqual(fixture.dock.pending, 1)
        XCTAssertEqual(panel.title, "Open Design for Terminal agent")
        panel.finish(.cancel)
        let result = try await asked.value
        XCTAssertEqual(result, #"{"status":"canceled"}"#)
        XCTAssertEqual(fixture.dock.pending, 0)
        XCTAssertEqual(fixture.dock.requested, 1)

        // The client gives up.
        let left = fixture.open()
        let abandoned = try await fixture.shownPanel()
        XCTAssertEqual(fixture.dock.pending, 1)
        left.cancel()
        do { _ = try await left.value; XCTFail("Nobody waits for this panel.") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertFalse(abandoned.isShown, "The panel stays for a call that ended.")
        XCTAssertEqual(fixture.dock.pending, 0)

        // The user takes the client's access back in Settings.
        let revoked = fixture.open()
        _ = try await fixture.shownPanel()
        fixture.server.access.revoke(fixture.client.id)
        fixture.panels.last?.finish(.cancel)
        do { _ = try await revoked.value; XCTFail("The client has no access.") }
        catch { XCTAssertEqual(error.localizedDescription, ProjectAgentError.denied.localizedDescription) }
        XCTAssertEqual(fixture.dock.pending, 0)
    }

    /// Above LAD's windows once the user is there, but not above other apps.
    func testTheOpenPanelIsInFrontOfDesignWindowsOnlyWhileLADIsActive() async throws {
        let fixture = try PanelFixture()
        defer { fixture.close() }
        let asked = fixture.open()
        let panel = try await fixture.shownPanel()
        let application = NSApplication.shared
        XCTAssertEqual(panel.level, application.isActive ? .modalPanel : .normal)
        for _ in 0..<2 {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: application)
            XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.normal.rawValue, "A click on a design window covers the panel.")
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: application)
            XCTAssertEqual(panel.level, .normal, "The panel covers the app the user went to.")
        }
        panel.finish(.cancel)
        _ = try await asked.value
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: application)
        XCTAssertEqual(panel.level, .normal)
    }

    func testTheOpenPanelDoesNotBringLADBackWhileItIsHidden() async throws {
        TestScreen.hold()
        guard !NSScreen.screens.isEmpty else { throw XCTSkip("A window server is required to hide the test process.") }
        let application = NSApplication.shared
        for answered in [false, true] {
            let fixture = try PanelFixture()
            defer { fixture.close() }
            application.hide(nil)
            defer { application.unhideWithoutActivation() }
            let deadline = ContinuousClock.now + .seconds(5)
            while !application.isHidden {
                guard ContinuousClock.now < deadline else { throw XCTSkip("The window server did not hide the test process.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            let asked = fixture.open()
            try await fixture.waitUntil { fixture.dock.pending == 1 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(fixture.panels.allSatisfy { !$0.isShown })
            if answered {
                application.unhideWithoutActivation()
                try await fixture.shownPanel().finish(.cancel)
                _ = try await asked.value
            } else {
                asked.cancel()
                do { _ = try await asked.value; XCTFail("Nobody waits for this panel.") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
                application.unhideWithoutActivation()
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertTrue(fixture.panels.allSatisfy { !$0.wasShown }, "The panel comes for a call that ended.")
            }
            XCTAssertEqual(fixture.dock.requested, 1)
            XCTAssertEqual(fixture.dock.pending, 0)
        }
    }
}

@MainActor
private final class PanelFixture {
    let dock = DockAttention()
    let server: ExternalAgentServer
    let client: ExternalAgentClient
    private(set) var panels: [StandInOpenPanel] = []
    private let preferences = TestPreferences()
    private let coordinator = ProjectWindowCoordinator(defaults: TestPreferences().defaults)

    init() throws {
        _ = NSApplication.shared
        server = ExternalAgentServer(defaults: preferences.defaults, coordinator: coordinator)
        client = try server.access.create(name: "Terminal agent", capabilities: [.manageProjects]).client
        server.agentPanel = ExternalAgentPanel(attention: dock.attention, makeOpenPanel: { [unowned self] in
            let panel = StandInOpenPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
            panels.append(panel)
            return panel
        })
    }

    /// The text of the call's result.
    func open() -> Task<String?, Error> {
        Task { [server, client] in
            let result = try await server.call(name: "lad_project_open", arguments: [:], client: client)
            return (result["content"] as? [[String: Any]])?.first?["text"] as? String
        }
    }

    func shownPanel() async throws -> StandInOpenPanel {
        try await waitUntil { self.panels.last?.isShown == true }
        return try XCTUnwrap(panels.last)
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LADError.message("The panel did not reach its expected state.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() { for panel in panels where panel.isShown { panel.finish(.cancel) } }
}

/// Never on the screen, and waits for no click.
private final class StandInOpenPanel: NSOpenPanel {
    private(set) var wasShown = false
    private var completion: ((NSApplication.ModalResponse) -> Void)?
    var isShown: Bool { completion != nil }

    override func begin(completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
        wasShown = true
        completion = handler
    }

    override func cancel(_ sender: Any?) { finish(.cancel) }

    func finish(_ response: NSApplication.ModalResponse) {
        let completion = completion
        self.completion = nil
        completion?(response)
    }
}
