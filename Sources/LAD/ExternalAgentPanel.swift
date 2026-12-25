import AppKit

/// Tells the user in the Dock that LAD waits for an answer. macOS does nothing
/// while LAD is active, and stops once the user goes there.
@MainActor
struct UserAttention {
    var request: @MainActor () -> Int = { NSApplication.shared.requestUserAttention(.informationalRequest) }
    var cancel: @MainActor (Int) -> Void = { NSApplication.shared.cancelUserAttentionRequest($0) }
}

/// Keeps a panel that waits for an answer above LAD's windows, whichever of
/// them the user clicks. Another app the user works in stays in front of it.
@MainActor
final class PanelLevel {
    private let observers: [NSObjectProtocol]

    init(_ panel: NSWindow) {
        let application = NSApplication.shared
        panel.level = application.isActive ? .modalPanel : .normal
        let levels: [(NSNotification.Name, NSWindow.Level)] = [
            (NSApplication.didBecomeActiveNotification, .modalPanel), (NSApplication.didResignActiveNotification, .normal)
        ]
        observers = levels.map { name, level in
            NotificationCenter.default.addObserver(forName: name, object: application, queue: .main) { [weak panel] _ in
                MainActor.assumeIsolated { panel?.level = level }
            }
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

/// Shows a panel an external agent asks for, usually while the user works in
/// another app, which keeps the keyboard.
@MainActor
struct ExternalAgentPanel {
    var attention = UserAttention()
    /// macOS makes no panel at times, such as while the display sleeps, which
    /// `NSOpenPanel()` cannot report; a nil panel never calls back.
    var makeOpenPanel: @MainActor () -> NSOpenPanel? = {
        NSOpenPanel.perform(NSSelectorFromString("openPanel"))?.takeUnretainedValue() as? NSOpenPanel
    }

    /// Ends with the panel, or closes it when the call that asked for it ends.
    func run(_ panel: NSSavePanel) async throws -> NSApplication.ModalResponse {
        let request = attention.request()
        defer { attention.cancel(request) }
        try await waitWhileHidden()
        var level: PanelLevel?
        defer { withExtendedLifetime(level) {} }
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
                level = PanelLevel(panel)
            }
        } onCancel: { Task { @MainActor in panel.cancel(nil) } }
        try Task.checkCancellation()
        return response
    }

    /// Any window shown while LAD is hidden would bring it back.
    private func waitWhileHidden() async throws {
        var shown = NotificationCenter.default.notifications(named: NSApplication.didUnhideNotification).map { _ in }.makeAsyncIterator()
        while NSApplication.shared.isHidden {
            guard await shown.next() != nil else { throw CancellationError() }
        }
        try Task.checkCancellation()
    }
}
