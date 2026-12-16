import AppKit
import SwiftUI

public struct SpellBarHelpView: View {
    public var onClose: (() -> Void)?

    public init(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "textformat.abc.dottedunderline")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SpellBar Help")
                        .font(.title2.weight(.semibold))
                    Text("Zero-mouse, keyboard-first spellchecking for macOS")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    helpSection("Core Shortcuts") {
                        shortcutRow("⌘;", "Inspect nearest misspelling or grammar issue; press a second time (or Return) to accept the highlighted fix and restore your cursor.")
                        shortcutRow("⇧⏎", "Fix & Advance — replace the current typo, keep your original cursor offset adjusted, and jump straight to the next misspelling.")
                        shortcutRow("e", "Custom Edit — open an inline text box inside the pill to type any replacement (⏎ fixes & returns cursor, ⇧⏎ fixes & advances, Esc cancels).")
                        shortcutRow("i", "Ignore for Session — skip all occurrences of the word in the current app for 12 hours (also skipped by ⌘⇧; batch auto-fix).")
                        shortcutRow("a", "Learn Word — permanently add the word to macOS LocalDictionary (honored by native apps and Chrome) and jump to the next misspelling.")
                        shortcutRow("n / ⌘'", "Skip to the next red-squiggly word without changing the current one.")
                        shortcutRow("h/l, j/k, Tab, ←→", "Cycle highlight across suggestions—or across Edit, Ignore, Learn, and Next when no suggestions exist.")
                        shortcutRow("1 – 5", "Directly commit suggestion #1 through #5.")
                        shortcutRow("⌘⇧;", "Batch Auto-Fix — fix all unambiguous high-confidence typos in the active field at once (skips code, camelCase, acronyms, flags, and ignored words).")
                        shortcutRow("Esc", "Dismiss SpellBar and restore your cursor to its original typing position.")
                    }

                    Divider()

                    helpSection("How Caret Restoration Works") {
                        Text("When you press ⌘;, SpellBar snapshots your current cursor position before selecting the misspelled word. Whether you accept a fix (⏎), chain multiple fixes (⇧⏎), type a custom replacement (e), or cancel (Esc), SpellBar computes any replacement length delta and restores your cursor right back to where you were typing.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    helpSection("Grammar & Multi-Word Issues") {
                        Text("When macOS selects a multi-word grammar issue (such as “some thing” with a blue dotted underline), SpellBar reads a bounded paragraph window around the selection and queries NSSpellChecker grammar corrections—falling back to a split-compound dictionary check—so it suggests “something” rather than unrelated single-word edits.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    helpSection("Per-App Session Ignore vs. Learn") {
                        Text("• **Ignore (i)** is scoped to the active application (by bundle ID) and expires automatically after 12 hours. Switching briefly to another app to copy a link won't clear your ignores, and ignoring a codename in Chrome won't bleed into Notes. You can clear all session ignores early from the SpellBar menu bar icon.\n• **Learn (a)** writes permanently to ~/Library/Spelling/LocalDictionary so both macOS apps and Chrome stop flagging the word.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    helpSection("Permissions & Gmail Setup") {
                        Text("SpellBar requires **Accessibility** permission to read selection bounds and restore your cursor. It never enables AXEnhancedUserInterface, so Chrome and Gmail stay lag-free.")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        Text("In Gmail, set Settings → General → Spelling to **Spelling suggestions off** while keeping Smart Compose and Grammar on so macOS ⌘; spellchecking handles typos cleanly.")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        Button("Open Accessibility Settings") {
                            AccessibilityBridge.shared.openAccessibilitySettings()
                        }
                        .controlSize(.small)
                        .focusable(false)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }

            Divider()

            HStack {
                Text(Self.versionFooterText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") {
                    onClose?()
                }
                .keyboardShortcut(.cancelAction)
                .focusable(false)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(width: 560, height: 600)
    }

    private static var versionFooterText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return "v\(version) · © 2026 Mark Sjurseth · MIT License"
    }

    @ViewBuilder
    private func helpSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }

    private func shortcutRow(_ keys: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(keys)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .frame(width: 112, alignment: .leading)
            Text(description)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
private final class ScrollableHelpWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleNavigationKey(event) {
            return
        }
        super.sendEvent(event)
    }

    private func handleNavigationKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Let Command/Control/Option shortcuts (e.g. Cmd+W, Cmd+Q) pass through
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            return false
        }

        let isShift = flags.contains(.shift)
        switch event.keyCode {
        case 53, 12: // Esc, q
            close()
            return true
        case 49: // Space (down) / Shift+Space (up)
            scrollBy(pages: isShift ? -0.85 : 0.85)
            return true
        case 121: // Page Down
            scrollBy(pages: 0.85)
            return true
        case 116: // Page Up
            scrollBy(pages: -0.85)
            return true
        case 38, 125: // j, Down Arrow
            scrollBy(points: 36)
            return true
        case 40, 126: // k, Up Arrow
            scrollBy(points: -36)
            return true
        case 115: // Home
            scrollToEdge(top: true)
            return true
        case 119: // End
            scrollToEdge(top: false)
            return true
        case 5: // g (top) / G (bottom)
            scrollToEdge(top: !isShift)
            return true
        default:
            return false
        }
    }

    private func findScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func scrollBy(pages: CGFloat) {
        guard let sv = findScrollView(in: contentView) else { return }
        let pageHeight = sv.contentView.bounds.height
        scrollBy(points: pageHeight * pages)
    }

    private func scrollBy(points delta: CGFloat) {
        guard let sv = findScrollView(in: contentView),
              let doc = sv.documentView else { return }
        let clip = sv.contentView
        let maxY = max(0, doc.bounds.height - clip.bounds.height)
        let signedDelta = doc.isFlipped ? delta : -delta
        let targetY = min(max(0, clip.bounds.origin.y + signedDelta), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        sv.reflectScrolledClipView(clip)
    }

    private func scrollToEdge(top: Bool) {
        guard let sv = findScrollView(in: contentView),
              let doc = sv.documentView else { return }
        let clip = sv.contentView
        let maxY = max(0, doc.bounds.height - clip.bounds.height)
        let targetY: CGFloat
        if doc.isFlipped {
            targetY = top ? 0 : maxY
        } else {
            targetY = top ? maxY : 0
        }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        sv.reflectScrolledClipView(clip)
    }
}

@MainActor
public final class SpellBarHelpWindowController {
    public static let shared = SpellBarHelpWindowController()
    private var window: NSWindow?

    public func show() {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = ScrollableHelpWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "SpellBar Help"
        win.isReleasedWhenClosed = false
        win.center()

        let hosting = NSHostingView(rootView: SpellBarHelpView(onClose: { [weak win] in
            win?.close()
        }))
        win.contentView = hosting
        self.window = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}
