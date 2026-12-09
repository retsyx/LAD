import AppKit

/// Quitting LAD, closing a design's last window, or opening another design in
/// it stops a request in progress only after the user confirms.
@MainActor
enum ProjectRequestStopConfirmation {
    static func confirmQuit(_ projects: [AppState]) -> Bool {
        guard !projects.isEmpty else { return true }
        let text = quitText(naming: projects.map(\.projectDisplayName))
        return alert(text, action: "Stop and Quit").runModal() == .alertFirstButtonReturn
    }

    static func confirmClose(_ project: AppState, in window: NSWindow) async -> Bool {
        let text = closeText(naming: project.projectDisplayName)
        return await alert(text, action: "Stop and Close").beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    static func confirmOpen(_ url: URL, stopping project: AppState, in window: NSWindow) async -> Bool {
        let text = openText(opening: url.deletingPathExtension().lastPathComponent, stopping: project.projectDisplayName)
        return await alert(text, action: "Stop and Open").beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    static func quitText(naming names: [String]) -> (message: String, information: String) {
        let quoted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { "“\($0)”" }
        guard quoted.count > 1 else {
            return ("Stop the request in progress and quit?", "The agent is still working on \(quoted.first ?? "").")
        }
        return ("Stop \(quoted.count) requests in progress and quit?",
                "Agents are still working on \(ListFormatter.localizedString(byJoining: quoted)).")
    }

    static func closeText(naming name: String) -> (message: String, information: String) {
        ("Stop the request in progress and close?", "The agent is still working on “\(name)”.")
    }

    static func openText(opening incoming: String, stopping name: String) -> (message: String, information: String) {
        ("Stop the request in progress and open “\(incoming)”?", "The agent is still working on “\(name)”.")
    }

    private static func alert(_ text: (message: String, information: String), action: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = text.message
        alert.informativeText = text.information
        alert.addButton(withTitle: action)
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }
}

/// Asks before closing a design window would stop its request. It wraps the
/// window's own delegate, which keeps handling every other message.
@MainActor
final class ProjectWindowCloseConfirmation: NSObject, NSWindowDelegate {
    private(set) weak var original: NSWindowDelegate?
    private let projectStoppedByClosing: @MainActor () -> AppState?
    private let confirm: @MainActor (AppState, NSWindow) async -> Bool
    private var isConfirming = false
    private var isConfirmed = false

    init(original: NSWindowDelegate?, projectStoppedByClosing: @escaping @MainActor () -> AppState?,
         confirm: @escaping @MainActor (AppState, NSWindow) async -> Bool) {
        self.original = original
        self.projectStoppedByClosing = projectStoppedByClosing
        self.confirm = confirm
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || original?.responds(to: aSelector) == true
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original?.responds(to: aSelector) == true ? original : nil
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        if !isConfirmed {
            guard !isConfirming else { return false }
            if let project = projectStoppedByClosing() {
                isConfirming = true
                Task { [weak self, weak window] in
                    guard let self, let window else { return }
                    let confirmed = await confirm(project, window)
                    isConfirming = false
                    guard confirmed else { return }
                    isConfirmed = true
                    window.performClose(nil)
                    isConfirmed = false
                }
                return false
            }
        }
        return original?.windowShouldClose?(window) ?? true
    }
}
