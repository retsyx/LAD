import AppKit
import UniformTypeIdentifiers

/// Ordinary successful autosaves stay silent. A failed save never turns Cancel
/// into permission to discard a design or terminate the application.
@MainActor
enum ProjectQuitSave {
    enum Choice { case save, dontSave, cancel }

    @discardableResult
    static func save(
        _ state: AppState,
        chooseAction: @MainActor (AppState) -> Choice = chooseAction,
        chooseURL: @MainActor (AppState) -> URL? = chooseDestination,
        onFailure: @MainActor (Error) -> Void = showError,
        resolveConflict: @MainActor (ProjectSaveConflict) -> ProjectSaveConflictPrompt.Choice = ProjectSaveConflictPrompt.chooseModally
    ) async -> Bool {
        while state.hasUnsavedChanges {
            if let conflict = state.saveConflict {
                let choice = resolveConflict(conflict)
                do { try await state.resolveSaveConflict(choice, closing: true) }
                catch where error is ProjectSaveConflict {} // The file changed again, so ask again.
                catch { onFailure(error) }
                if case .cancel = choice { return false }
                continue
            }
            switch chooseAction(state) {
            case .dontSave: return true
            case .cancel: return false
            case .save: break
            }
            guard let url = chooseURL(state) else { return false }
            do { try await state.saveProjectForQuit(to: url) }
            catch {
                onFailure(error)
                // Another place would not help.
                if error is ProjectNotSavable { return false }
            }
        }
        return true
    }

    private static func chooseAction(_ state: AppState) -> Choice {
        let alert = NSAlert()
        alert.messageText = "Save changes to “\(state.title)” before quitting?"
        alert.informativeText = "Your latest changes could not be saved automatically."
        alert.addButton(withTitle: "Save…")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = [.command]
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .dontSave
        default: return .cancel
        }
    }

    private static func chooseDestination(_ state: AppState) -> URL? {
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("LAD.SaveUnsavedProject")
        panel.title = "Save Unsaved Design"
        panel.allowedContentTypes = [ProjectPackage.contentType]
        panel.nameFieldStringValue = "\(state.suggestedFilename()).lad"
        panel.directoryURL = state.projectURL?.deletingLastPathComponent()
        return state.chooseSaveTarget(in: panel) { SavePanelPresentation.runModal($0) == .OK ? $0.url : nil }
    }

    private static func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "The design could not be saved."
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
