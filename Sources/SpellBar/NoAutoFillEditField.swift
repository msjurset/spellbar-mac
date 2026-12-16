import AppKit
import SwiftUI

/// Pre-configured field editor that suppresses macOS 14/15/26 inline prediction,
/// Writing Tools, and text-completion popups, while intercepting Return / Shift+Return / Esc.
@MainActor
public final class SpellBarFieldEditor: NSTextView {
    public var onCommit: (() -> Void)?
    public var onCommitAndAdvance: (() -> Void)?
    public var onCancel: (() -> Void)?

    public override func complete(_ sender: Any?) {}

    public override func completions(
        forPartialWordRange charRange: NSRange,
        indexOfSelectedItem index: UnsafeMutablePointer<Int>
    ) -> [String]? {
        nil
    }

    public override var rangeForUserCompletion: NSRange {
        NSRange(location: NSNotFound, length: 0)
    }

    public override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isPlainOrShift = flags.subtracting([.shift, .numericPad, .function]).isEmpty
            if isPlainOrShift {
                switch event.keyCode {
                case 36, 76: // Return / Keypad Enter
                    if flags.contains(.shift) {
                        onCommitAndAdvance?()
                    } else {
                        onCommit?()
                    }
                    return
                case 53: // Escape
                    onCancel?()
                    return
                default:
                    break
                }
            }
        }
        super.keyDown(with: event)
    }
}

@MainActor
public func configureNoAutoFillEditor(_ editor: NSTextView) {
    editor.isAutomaticTextCompletionEnabled = false
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.isContinuousSpellCheckingEnabled = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticDataDetectionEnabled = false
    editor.isAutomaticLinkDetectionEnabled = false
    if #available(macOS 14.0, *) {
        editor.inlinePredictionType = .no
    }
    if #available(macOS 15.0, *) {
        editor.writingToolsBehavior = .none
        editor.allowedWritingToolsResultOptions = []
    }
}

@MainActor
public let sharedSpellBarFieldEditor: SpellBarFieldEditor = {
    let editor = SpellBarFieldEditor()
    editor.isFieldEditor = true
    configureNoAutoFillEditor(editor)
    return editor
}()

public final class NoAutoFillTextFieldCell: NSTextFieldCell {
    public override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let configured = super.setUpFieldEditorAttributes(textObj)
        if let editor = configured as? NSTextView {
            MainActor.assumeIsolated {
                configureNoAutoFillEditor(editor)
            }
        }
        return configured
    }
}

public final class NoAutoFillTextField: NSTextField {
    public override class var cellClass: AnyClass? {
        get { NoAutoFillTextFieldCell.self }
        set {}
    }

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if let editor = currentEditor() as? NSTextView {
            configureNoAutoFillEditor(editor)
        }
        return ok
    }

    public override func textDidBeginEditing(_ notification: Notification) {
        super.textDidBeginEditing(notification)
        if let editor = currentEditor() as? NSTextView {
            configureNoAutoFillEditor(editor)
        }
    }

    public override func textShouldBeginEditing(_ textObject: NSText) -> Bool {
        if let editor = textObject as? NSTextView {
            configureNoAutoFillEditor(editor)
        }
        return super.textShouldBeginEditing(textObject)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown && event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers {
            case "v":
                if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
            case "c":
                if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
            case "x":
                if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
            case "a":
                if NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) { return true }
            case "z":
                if NSApp.sendAction(Selector(("undo:")), to: nil, from: self) { return true }
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Compact dark-themed inline edit input for SpellBar's Edit (`e`) mode.
/// Uses `NoAutoFillTextField` (never SwiftUI `TextField`) with SwiftUI placeholder overlay.
public struct InlineEditField: View {
    let placeholder: String
    @Binding var text: String
    var onCommit: () -> Void
    var onCommitAndAdvance: () -> Void
    var onCancel: () -> Void

    public init(
        placeholder: String,
        text: Binding<String>,
        onCommit: @escaping () -> Void,
        onCommitAndAdvance: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.placeholder = placeholder
        self._text = text
        self.onCommit = onCommit
        self.onCommitAndAdvance = onCommitAndAdvance
        self.onCancel = onCancel
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.38))
                    .allowsHitTesting(false)
            }
            InlineEditFieldRepresentable(
                text: $text,
                onCommit: onCommit,
                onCommitAndAdvance: onCommitAndAdvance,
                onCancel: onCancel
            )
            .frame(height: 20)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.indigo.opacity(0.8), lineWidth: 1)
        )
    }
}

private struct InlineEditFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    var onCommit: () -> Void
    var onCommitAndAdvance: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NoAutoFillTextField {
        let tf = NoAutoFillTextField()
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        tf.textColor = .white
        tf.placeholderString = ""
        tf.usesSingleLineMode = true
        tf.cell?.isScrollable = true
        tf.cell?.wraps = false
        tf.delegate = context.coordinator
        tf.stringValue = text

        let focusField: () -> Void = {
            if let window = tf.window {
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(tf)
                if let editor = tf.currentEditor() as? SpellBarFieldEditor {
                    editor.insertionPointColor = .white
                    editor.onCommit = { context.coordinator.parent.onCommit() }
                    editor.onCommitAndAdvance = { context.coordinator.parent.onCommitAndAdvance() }
                    editor.onCancel = { context.coordinator.parent.onCancel() }
                }
            }
        }
        DispatchQueue.main.async(execute: focusField)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: focusField)
        return tf
    }

    func updateNSView(_ nsView: NoAutoFillTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if let editor = nsView.currentEditor() as? SpellBarFieldEditor {
            editor.onCommit = { context.coordinator.parent.onCommit() }
            editor.onCommitAndAdvance = { context.coordinator.parent.onCommitAndAdvance() }
            editor.onCancel = { context.coordinator.parent.onCancel() }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineEditFieldRepresentable

        init(_ parent: InlineEditFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            parent.text = tf.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let isShift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                if isShift {
                    parent.onCommitAndAdvance()
                } else {
                    parent.onCommit()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}
