import AppKit
import SwiftUI

public final class FloatingPillPanel: NSPanel, NSWindowDelegate {
    private let hostingView: NSHostingView<SpellBarView>
    public var allowsKeyFocus: Bool = false

    public init(state: SpellBarState) {
        self.hostingView = NSHostingView(rootView: SpellBarView(state: state))

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 68),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isFloatingPanel = true
        self.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isMovableByWindowBackground = true
        self.delegate = self

        hostingView.frame = self.contentView?.bounds ?? .zero
        hostingView.autoresizingMask = [.width, .height]
        self.contentView = hostingView
    }

    public override var canBecomeKey: Bool { allowsKeyFocus }
    public override var canBecomeMain: Bool { false }

    public func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        if client is NSTextField || client is NSTextFieldCell {
            configureNoAutoFillEditor(sharedSpellBarFieldEditor)
            return sharedSpellBarFieldEditor
        }
        return nil
    }

    /// Sizes the panel to fit the SwiftUI view and positions it near `anchorPoint` (AppKit bottom-left screen coordinates).
    public func show(near anchorPoint: NSPoint) {
        allowsKeyFocus = false
        layoutAndPosition(near: anchorPoint)
        orderFrontRegardless()
    }

    /// Shows the panel in key-focusable edit mode and activates SpellBar briefly so the inline
    /// `NoAutoFillTextField` reliably receives keyboard input instead of leaking keystrokes to the target app.
    public func beginKeyEdit(near anchorPoint: NSPoint) {
        allowsKeyFocus = true
        layoutAndPosition(near: anchorPoint)
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    /// Releases key focus cleanly so keyboard input immediately returns to the underlying target app.
    public func endKeyEdit() {
        allowsKeyFocus = false
        makeFirstResponder(nil)
        resignKey()
    }

    private func layoutAndPosition(near anchorPoint: NSPoint) {
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let width = max(260, fitting.width)
        let height = max(44, fitting.height)

        let screen = NSScreen.screens.first(where: { NSMouseInRect(anchorPoint, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = anchorPoint.x
        // Prefer placing just below the word; if too close to bottom of screen, place above
        var y = anchorPoint.y - height - 8
        if y < visible.minY + 12 {
            y = anchorPoint.y + 28
        }

        // Clamp within visible screen bounds
        x = max(visible.minX + 12, min(x, visible.maxX - width - 12))
        y = max(visible.minY + 12, min(y, visible.maxY - height - 12))

        setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}
