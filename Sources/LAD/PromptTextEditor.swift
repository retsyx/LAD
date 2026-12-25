import AppKit
import SwiftUI

struct PromptImagePayload: Sendable {
    var data: Data
    var name: String = "Pasted image"
}

enum PromptAttachmentInput: Sendable {
    case files([URL])
    case images([PromptImagePayload])

    func attachments() throws -> [SourceAttachment] {
        switch self {
        case .files(let urls): return try SourceImport.load(urls: urls)
        case .images(let images):
            guard images.count <= SourceImport.maximumImages else {
                throw LADError.message("Too many images were pasted at once.")
            }
            return try images.map { try SourceImport.imageAttachment(data: $0.data, name: $0.name) }
        }
    }
}

enum PromptAttachmentPasteboard {
    /// Best first: an uncompressed copy is used only when it is all there is.
    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, NSPasteboard.PasteboardType("public.jpeg"),
        NSPasteboard.PasteboardType("public.heic"), NSPasteboard.PasteboardType("public.heif"),
        NSPasteboard.PasteboardType("com.compuserve.gif"), NSPasteboard.PasteboardType("public.svg-image"), .tiff, NSPasteboard.PasteboardType("com.microsoft.bmp")
    ]
    static let draggedTypes: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes

    /// Drag hover examines representations only. Image bytes are read once
    /// when the drop or paste is accepted, never repeatedly during navigation.
    static func canRead(_ pasteboard: NSPasteboard) -> Bool {
        PromptFilePaths.urls(from: pasteboard) != nil ||
            (pasteboard.pasteboardItems?.contains { item in imageTypes.contains { item.types.contains($0) } } ?? false)
    }

    static func imageURLs(from pasteboard: NSPasteboard) -> [URL]? {
        guard let urls = PromptFilePaths.urls(from: pasteboard), !urls.isEmpty,
              urls.allSatisfy({ SourceImport.isImageURL($0) }) else { return nil }
        return urls
    }

    static func containsImages(_ pasteboard: NSPasteboard) -> Bool {
        if imageURLs(from: pasteboard) != nil { return true }
        guard PromptFilePaths.urls(from: pasteboard) == nil else { return false }
        return pasteboard.pasteboardItems?.contains { item in imageTypes.contains { item.types.contains($0) } } ?? false
    }

    static func containsText(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.pasteboardItems?.contains { text(of: $0) != nil } ?? false
    }

    /// Text goes before a picture of it, which spreadsheets and word
    /// processors copy along. Files and web images only name themselves.
    static func prefersText(_ pasteboard: NSPasteboard) -> Bool {
        PromptFilePaths.urls(from: pasteboard) == nil && pasteboard.pasteboardItems?.contains(where: isText) ?? false
    }

    private static func isText(_ item: NSPasteboardItem) -> Bool {
        text(of: item).map { !isAddress($0) } ?? false
    }

    /// An image in rich text leaves only an attachment character in the text.
    private static func text(of item: NSPasteboardItem) -> String? {
        let blank = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))
        guard let text = item.string(forType: .string)?.trimmingCharacters(in: blank), !text.isEmpty else { return nil }
        return text
    }

    /// An image copied from a web page has its address as text.
    private static func isAddress(_ text: String) -> Bool {
        text.range(of: "^(data:image/|(blob:)?[a-z][a-z0-9+.-]*://\\S+$)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func images(from pasteboard: NSPasteboard) -> [PromptImagePayload]? {
        // Finder often provides a TIFF icon alongside its URL. Its actual
        // file wins over that decorative representation.
        guard PromptFilePaths.urls(from: pasteboard) == nil,
              let items = pasteboard.pasteboardItems else { return nil }
        var images: [PromptImagePayload] = []
        for item in items where !isText(item) {
            guard let type = imageTypes.first(where: { item.types.contains($0) }),
                  let bytes = item.data(forType: type) else { continue }
            images.append(PromptImagePayload(data: bytes))
            // One extra item reports the over-limit batch without copying an
            // unbounded collection of pasteboard payloads into the process.
            if images.count > SourceImport.maximumImages { break }
        }
        return images.isEmpty ? nil : images
    }
}

/// A plain native text editor keeps normal text/undo behavior while routing
/// image paste through attachments instead of embedding rich text or RTFD.
struct PromptTextEditor: NSViewRepresentable {
    @Binding var text: String
    var isFocused: Bool
    var takesText = true
    var onFocus: @MainActor () -> Void
    var onBlur: @MainActor () -> Void
    var onAttachFiles: @MainActor ([URL]) -> Void
    var onAttachImages: @MainActor ([PromptImagePayload]) -> Void
    var onSubmit: (@MainActor () -> Void)? = nil
    var onDispatchNextQueuedRequest: (@MainActor () -> Void)? = nil
    @Environment(\.looksOff) private var looksOff

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = PromptTextView(frame: .zero)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.drawsBackground = false
        editor.backgroundColor = .clear
        editor.textColor = .labelColor
        editor.font = .systemFont(ofSize: 12)
        editor.textContainerInset = NSSize(width: 5, height: 0)
        editor.textContainer?.lineFragmentPadding = 0
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel("Design prompt")
        editor.setAccessibilityIdentifier("projectPromptEditor")
        editor.delegate = context.coordinator
        scroll.documentView = editor
        context.coordinator.editor = editor
        configure(editor, coordinator: context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? PromptTextView else { return }
        configure(editor, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let editor = scroll.documentView as? PromptTextView else { return }
        editor.onFocus = nil; editor.onBlur = nil; editor.onCompose = nil; editor.onExcess = nil
        editor.onAttachFiles = nil; editor.onAttachImages = nil
        editor.onSubmit = nil; editor.onDispatchNextQueuedRequest = nil
        editor.delegate = nil
        coordinator.editor = nil
    }

    private func configure(_ editor: PromptTextView, coordinator: Coordinator) {
        coordinator.writeText = { text = $0 }
        editor.onFocus = onFocus; editor.onBlur = onBlur
        editor.onCompose = { [weak coordinator] in coordinator?.readText() }
        editor.onExcess = { [weak coordinator] in coordinator?.writeText?($0) }
        editor.onAttachFiles = onAttachFiles; editor.onAttachImages = onAttachImages
        editor.onSubmit = onSubmit; editor.onDispatchNextQueuedRequest = onDispatchNextQueuedRequest
        editor.takesText = takesText
        // Without the insertion point it looks off too.
        if looksOff == editor.isEditable { editor.isEditable = !looksOff }
        if editor.enteredText != text { coordinator.replaceText(of: editor, with: text) }
        coordinator.wantsFocus = isFocused
        coordinator.focusIfRequested()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var editor: PromptTextView?
        var writeText: ((String) -> Void)?
        var wantsFocus = false
        private var focusScheduled = false
        private var replacesText = false
        /// The window undoes a focused text view with the manager its
        /// delegate supplies, keeping typing apart from the window's own
        /// manager, which logs the viewport's part visibility changes.
        private let textUndoManager = UndoManager()

        override init() {
            super.init()
            // AppKit doesn't report that Undo or Redo changed the text.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(readText), name: name, object: textUndoManager)
            }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { textUndoManager }

        func textDidChange(_ notification: Notification) { readText() }

        @objc func readText() {
            guard !replacesText, let editor else { return }
            writeText?(editor.enteredText)
        }

        /// The app changed the prompt, as by sending it. An input method told
        /// to discard what it composes can still commit it, so that goes first.
        func replaceText(of editor: PromptTextView, with text: String) {
            replacesText = true
            defer { replacesText = false }
            if editor.hasMarkedText() { editor.inputContext?.discardMarkedText() }
            let range = editor.selectedRange()
            editor.string = text
            let count = (text as NSString).length
            let location = min(range.location == NSNotFound ? count : range.location, count)
            editor.setSelectedRange(NSRange(location: location, length: min(range.length, count - location)))
            editor.undoManager?.removeAllActions()
        }

        func focusIfRequested() {
            guard wantsFocus, !focusScheduled, editor?.window?.firstResponder !== editor else { return }
            focusScheduled = true
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self else { return }
                self.focusScheduled = false
                guard self.wantsFocus, let editor = self.editor, let window = editor.window else { return }
                window.makeFirstResponder(editor)
            }
        }
    }
}

extension NSWindow {
    /// A text field being edited has the keyboard through an editable text view.
    var isEditingTextOutsidePrompt: Bool {
        guard let editor = firstResponder as? NSTextView else { return false }
        return editor.isEditable && !(editor is PromptTextView)
    }
}

@MainActor
final class PromptTextView: NSTextView {
    var onFocus: (() -> Void)?
    var onBlur: (() -> Void)?
    var onCompose: (() -> Void)?
    /// Gets a text that is too long for a request, only to refuse it.
    var onExcess: ((String) -> Void)?
    var onAttachFiles: (([URL]) -> Void)?
    var onAttachImages: (([PromptImagePayload]) -> Void)?
    var onSubmit: (() -> Void)?
    var onDispatchNextQueuedRequest: (() -> Void)?
    /// While it takes none it can still have the keyboard, so that what is
    /// typed goes nowhere else.
    var takesText = true

    /// Marked text is what an input method composes, or a completion macOS
    /// proposes behind the typed text.
    private var marksCompletion = false
    private var isComposing: Bool { hasMarkedText() && !marksCompletion }

    /// The text with what is being composed, without a proposed completion.
    var enteredText: String {
        var text = string
        if hasMarkedText(), marksCompletion { text = (text as NSString).replacingCharacters(in: markedRange(), with: "") }
        // Comparing AppKit's own form of a long text takes many times longer.
        text.makeContiguousUTF8()
        return text
    }

    /// AppKit asks however text is entered, and leaves the text, the selection
    /// and undo as they are if it may not.
    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard takesText else { return false }
        if let excess = excess(in: affectedCharRange, replacementString: replacementString) {
            onExcess?(excess)
            return false
        }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    /// The whole text, if the change would make it too long for a request.
    private func excess(in range: NSRange, replacementString: String?) -> String? {
        // A UTF-16 unit takes at most three bytes.
        guard let replacementString, !replacementString.isEmpty, let length = textStorage?.length,
              (length - range.length + replacementString.utf16.count) * 3 > ProjectStore.maximumDraftBytes else { return nil }
        let text = (string as NSString).replacingCharacters(in: range, with: replacementString)
        return text.utf8.count > ProjectStore.maximumDraftBytes ? text : nil
    }

    /// AppKit reports a change of the text only once it is committed.
    override func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let marked = text as? NSAttributedString ?? NSAttributedString()
        marksCompletion = marked.length > 0 && marked.attribute(Self.completion, at: 0, effectiveRange: nil) != nil
        super.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
        onCompose?()
    }

    /// How AppKit tells its proposed completions from composed text.
    private static let completion = NSAttributedString.Key("NSTextCompletion")

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, !isComposing, isReturn(event),
           requestModifiers(event) == .command {
            onDispatchNextQueuedRequest?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // Let the input method confirm composed text before interpreting a
        // Return as a request action.
        if !isComposing, isReturn(event) {
            switch requestModifiers(event) {
            case []:
                onSubmit?()
                return
            case .option:
                insertNewline(nil)
                return
            case .command:
                onDispatchNextQueuedRequest?()
                return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    private func isReturn(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    private func requestModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection([.command, .option, .control, .shift])
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        PromptAttachmentPasteboard.draggedTypes + super.readablePasteboardTypes.filter {
            !PromptAttachmentPasteboard.draggedTypes.contains($0)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocus?() }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { onBlur?() }
        return result
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if !PromptAttachmentPasteboard.containsText(.general), attachImages(from: .general) { return }
        super.pasteAsPlainText(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)),
           (onAttachFiles != nil || onAttachImages != nil), PromptAttachmentPasteboard.containsImages(.general) {
            return isEditable
        }
        return super.validateUserInterfaceItem(item)
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        // Pasting as plain text asks for the text itself.
        guard PromptAttachmentPasteboard.draggedTypes.contains(type) else { return super.readSelection(from: pboard, type: type) }
        let attached = attachImages(from: pboard)
        if PromptAttachmentPasteboard.prefersText(pboard) { return super.readSelection(from: pboard, type: .string) || attached }
        return attached || super.readSelection(from: pboard, type: type)
    }

    @discardableResult
    func attachImages(from pasteboard: NSPasteboard) -> Bool {
        if let urls = PromptAttachmentPasteboard.imageURLs(from: pasteboard), let onAttachFiles {
            onAttachFiles(urls)
            return true
        }
        if let images = PromptAttachmentPasteboard.images(from: pasteboard), let onAttachImages {
            onAttachImages(images)
            return true
        }
        return false
    }
}
