import AppKit
import SwiftUI

/// A shortcut on a SwiftUI button may be consumed by a different editor in
/// the same window. Only the focused text view may save this draft.
private final class CodeDraftTextView: NSTextView {
    var saveDraft: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, isEditable, !hasMarkedText(), let saveDraft,
           event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "s" {
            saveDraft()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A plain code field. Don't let system text substitutions change quotes, dashes or indentation.
struct CodeDraftEditor: NSViewRepresentable {
    @Binding var text: String
    let identifier: String
    var ready: ((NSTextView) -> Void)?
    var save: (() -> Void)?
    @Environment(\.isEnabled) private var enabled

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var binding: Binding<String>
        init(_ binding: Binding<String>) { self.binding = binding }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { binding.wrappedValue = editor.string }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($text) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = CodeDraftTextView(frame: .zero)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        scroll.documentView = editor
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.delegate = context.coordinator
        editor.setAccessibilityIdentifier(identifier)
        editor.string = text
        if let ready { DispatchQueue.main.async { [weak editor] in if let editor { ready(editor) } } }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.binding = $text
        guard let editor = scroll.documentView as? CodeDraftTextView else { return }
        editor.saveDraft = save
        editor.isEditable = enabled
        if !editor.hasMarkedText(), editor.string != text { editor.string = text }
    }
}
