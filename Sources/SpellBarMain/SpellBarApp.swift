import AppKit
import Carbon.HIToolbox
import SpellBarLib
import SwiftUI

private let hotKeySignature: OSType = 0x53504C42 // 'SPLB'

private let modalPassThroughKeyCodes: Set<Int> = [
    kVK_Tab,
    kVK_Return,
    kVK_ANSI_KeypadEnter,
    kVK_DownArrow,
    kVK_UpArrow,
    kVK_LeftArrow,
    kVK_RightArrow,
    kVK_Escape,
    kVK_ANSI_N,
    kVK_ANSI_Quote,
    kVK_ANSI_1,
    kVK_ANSI_2,
    kVK_ANSI_3,
    kVK_ANSI_4,
    kVK_ANSI_5,
    kVK_ANSI_Semicolon,
    kVK_ANSI_H,
    kVK_ANSI_L,
    kVK_ANSI_J,
    kVK_ANSI_K,
    kVK_ANSI_I,
    kVK_ANSI_A,
    kVK_ANSI_E,
    kVK_ANSI_Slash
]

private func modalKeySwallowTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = SpellBarController.sharedKeySwallowTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }
    guard type == .keyDown else {
        return Unmanaged.passUnretained(event)
    }
    let flags = event.flags
    if flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
        return Unmanaged.passUnretained(event)
    }
    let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
    if modalPassThroughKeyCodes.contains(keyCode) {
        return Unmanaged.passUnretained(event)
    }
    // Swallow stray typing keys while the modal pill is open so they never overwrite the highlighted word
    return nil
}

private func carbonHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event = event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == hotKeySignature else {
        return OSStatus(eventNotHandledErr)
    }

    let id = hotKeyID.id
    DispatchQueue.main.async {
        SpellBarController.shared.handleHotKey(id: id)
    }
    return noErr
}

// MARK: - LaunchAgent Helper

enum LaunchAgentManager {
    private static let label = "com.msjurset.SpellBar"
    private static var plistPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/LaunchAgents/\(label).plist"
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    static func setEnabled(_ enabled: Bool) {
        let uid = getuid()
        if enabled {
            let appPath = "/Applications/SpellBar.app/Contents/MacOS/SpellBar"
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(label)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>\(appPath)</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <false/>
            </dict>
            </plist>
            """
            try? plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["bootstrap", "gui/\(uid)", plistPath]
            try? proc.run()
            proc.waitUntilExit()
        } else {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            proc.arguments = ["bootout", "gui/\(uid)/\(label)"]
            try? proc.run()
            proc.waitUntilExit()
            try? FileManager.default.removeItem(atPath: plistPath)
        }
    }
}

// MARK: - Main Controller

@MainActor
final class SpellBarController: NSObject {
    static let shared = SpellBarController()
    nonisolated(unsafe) static var sharedKeySwallowTap: CFMachPort?

    private var statusItem: NSStatusItem!
    private let state = SpellBarState()
    private var panel: FloatingPillPanel!

    private var primaryHotKeyRef: EventHotKeyRef?   // Cmd + ;
    private var instantHotKeyRef: EventHotKeyRef?   // Cmd + Shift + ;
    private var modalHotKeyRefs: [EventHotKeyRef] = []
    private var keySwallowRunLoopSource: CFRunLoopSource?

    private var targetPID: pid_t = 0
    private var targetAppScope: String = "global"
    private var currentAnalysis: WordAnalysis?
    private var savedCaretSnapshot: CaretSnapshot?
    private var lastAnchor: NSPoint = .zero
    private var hasUncollapsedSpellBarSelection: Bool = false
    private var pillShownAt: TimeInterval = 0
    private var isRunningBatch: Bool = false
    private var batchFinishedAt: TimeInterval = 0
    private var outsideClickMonitor: Any?
    private var outsideKeyMonitor: Any?
    private var autoDismissWorkItem: DispatchWorkItem?

    func setup() {
        panel = FloatingPillPanel(state: state)

        state.onCommitSuggestion = { [weak self] chosen in
            self?.commitReplacement(chosen)
        }
        state.onCommitAndAdvance = { [weak self] chosen in
            self?.commitReplacementAndAdvance(chosen)
        }
        state.onStartEdit = { [weak self] word in
            self?.enterEditMode(for: word)
        }
        state.onCommitCustomEdit = { [weak self] typed, advance in
            self?.finishCustomEdit(typedText: typed, advance: advance)
        }
        state.onCancelEdit = { [weak self] in
            self?.cancelCustomEdit()
        }
        state.onIgnoreWord = { [weak self] word in
            self?.ignoreCurrentWord(word)
        }
        state.onLearnWord = { [weak self] word in
            self?.learnCurrentWord(word)
        }
        state.onNextMisspelled = { [weak self] in
            self?.skipToNextMisspelled()
        }
        state.onOpenHelp = { [weak self] in
            self?.openHelpFromPill()
        }
        state.onDismiss = { [weak self] in
            self?.dismissPill(collapseSelection: true)
        }

        setupStatusItem()
        setupMainMenu()
        installCarbonEventHandler()
        registerPrimaryHotKeys()

        // Prompt for Accessibility on first launch if not yet granted
        if !AccessibilityBridge.shared.isTrusted {
            _ = AccessibilityBridge.shared.promptForTrustIfNeeded()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                Task { @MainActor in
                    if let self = self, self.panel.isVisible,
                       app.processIdentifier != self.targetPID,
                       app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                        self.dismissPill(collapseSelection: false)
                    }
                }
            }
        }
    }

    // MARK: - Status Bar Menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "textformat.abc.dottedunderline", accessibilityDescription: "SpellBar") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "Abc"
            }
        }
        rebuildMenu()
    }

    /// Standard main menu so macOS shortcut inspectors (including KeyCue) and standard Cmd+W/Cmd+Q/Cmd+? work cleanly.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "SpellBar")
        appMenu.addItem(withTitle: "Quit SpellBar", action: #selector(quitApp), keyEquivalent: "q").target = self
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let spellMenuItem = NSMenuItem()
        let spellMenu = NSMenu(title: "SpellBar")

        let checkItem = NSMenuItem(title: "Check & Fix Misspelled Word", action: #selector(triggerFromMenu), keyEquivalent: ";")
        checkItem.keyEquivalentModifierMask = [.command]
        checkItem.target = self
        spellMenu.addItem(checkItem)

        let batchItem = NSMenuItem(title: "Batch Auto-Fix All Typos", action: #selector(triggerBatchFromMenu), keyEquivalent: ";")
        batchItem.keyEquivalentModifierMask = [.command, .shift]
        batchItem.target = self
        spellMenu.addItem(batchItem)

        spellMenu.addItem(.separator())

        let nextItem = NSMenuItem(title: "Next Misspelled Word", action: #selector(triggerNextFromMenu), keyEquivalent: "'")
        nextItem.keyEquivalentModifierMask = [.command]
        nextItem.target = self
        spellMenu.addItem(nextItem)

        let closeItem = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        spellMenu.addItem(closeItem)

        spellMenuItem.submenu = spellMenu
        mainMenu.addItem(spellMenuItem)

        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        let helpEntry = NSMenuItem(title: "SpellBar Help", action: #selector(openHelpWindow), keyEquivalent: "?")
        helpEntry.target = self
        helpMenu.addItem(helpEntry)
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.helpMenu = helpMenu
    }

    @objc private func triggerNextFromMenu() {
        skipToNextMisspelled()
    }

    @objc private func rebuildMenu() {
        let menu = NSMenu()

        let trusted = AccessibilityBridge.shared.isTrusted
        let statusTitle = trusted ? "✓ Accessibility Active" : "⚠️ Grant Accessibility Permission…"
        let statusItemMenu = NSMenuItem(title: statusTitle, action: #selector(handlePermissionClick), keyEquivalent: "")
        statusItemMenu.target = self
        menu.addItem(statusItemMenu)

        menu.addItem(.separator())

        let checkItem = NSMenuItem(title: "Check & Fix Misspelled Word", action: #selector(triggerFromMenu), keyEquivalent: ";")
        checkItem.keyEquivalentModifierMask = [.command]
        checkItem.target = self
        menu.addItem(checkItem)

        let batchItem = NSMenuItem(title: "Batch Auto-Fix All Typos", action: #selector(triggerBatchFromMenu), keyEquivalent: ";")
        batchItem.keyEquivalentModifierMask = [.command, .shift]
        batchItem.target = self
        menu.addItem(batchItem)

        menu.addItem(.separator())

        let helpHeader = NSMenuItem(title: "Shortcuts While Bar is Open:", action: nil, keyEquivalent: "")
        helpHeader.isEnabled = false
        menu.addItem(helpHeader)

        for hint in [
            "  ⌘; or Return — Accept highlighted fix",
            "  ⇧Return — Fix & jump to next misspelling",
            "  e — Type custom replacement",
            "  h / l (or Tab / Arrows) — Cycle suggestions",
            "  1–5 — Pick suggestion by number",
            "  i — Ignore word for this session",
            "  a — Learn word (add to dictionary)",
            "  n or ⌘' — Jump to next red squiggly",
            "  ⌘⇧; — Batch auto-fix all safe typos",
            "  Esc — Dismiss & restore cursor"
        ] {
            let item = NSMenuItem(title: hint, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        SpellEngine.shared.pruneExpiredIgnores()
        let ignoredCount = SpellEngine.shared.sessionIgnoredWords.count
        if ignoredCount > 0 {
            menu.addItem(.separator())
            let clearIgnoredItem = NSMenuItem(
                title: "Clear Session Ignored Words (\(ignoredCount))",
                action: #selector(clearSessionIgnoredWords),
                keyEquivalent: ""
            )
            clearIgnoredItem.target = self
            menu.addItem(clearIgnoredItem)
        }

        menu.addItem(.separator())

        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = LaunchAgentManager.isEnabled ? .on : .off
        menu.addItem(launchItem)

        let helpItem = NSMenuItem(title: "SpellBar Help…", action: #selector(openHelpWindow), keyEquivalent: "?")
        helpItem.target = self
        menu.addItem(helpItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit SpellBar", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func handlePermissionClick() {
        if !AccessibilityBridge.shared.isTrusted {
            _ = AccessibilityBridge.shared.promptForTrustIfNeeded()
            AccessibilityBridge.shared.openAccessibilitySettings()
        }
        rebuildMenu()
    }

    @objc private func triggerFromMenu() {
        handlePrimaryTrigger()
    }

    @objc private func triggerBatchFromMenu() {
        handleBatchAutoFixTrigger()
    }

    @objc private func toggleLaunchAtLogin() {
        LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled)
        rebuildMenu()
    }

    @objc private func clearSessionIgnoredWords() {
        SpellEngine.shared.clearSessionIgnoredWords()
        rebuildMenu()
    }

    @objc private func openHelpWindow() {
        SpellBarHelpWindowController.shared.show()
    }

    private func openHelpFromPill() {
        dismissPill(collapseSelection: true)
        SpellBarHelpWindowController.shared.show()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Carbon HotKey Registration

    private func installCarbonEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            carbonHotKeyHandler,
            1,
            &eventType,
            nil,
            nil
        )
    }

    private func registerPrimaryHotKeys() {
        if primaryHotKeyRef == nil {
            let id1 = EventHotKeyID(signature: hotKeySignature, id: 1)
            RegisterEventHotKey(
                UInt32(kVK_ANSI_Semicolon),
                UInt32(cmdKey),
                id1,
                GetApplicationEventTarget(),
                0,
                &primaryHotKeyRef
            )
        }
        if instantHotKeyRef == nil {
            let id2 = EventHotKeyID(signature: hotKeySignature, id: 2)
            RegisterEventHotKey(
                UInt32(kVK_ANSI_Semicolon),
                UInt32(cmdKey | shiftKey),
                id2,
                GetApplicationEventTarget(),
                0,
                &instantHotKeyRef
            )
        }
    }

    private func unregisterPrimaryHotKeys() {
        if let ref = primaryHotKeyRef {
            UnregisterEventHotKey(ref)
            primaryHotKeyRef = nil
        }
        if let ref = instantHotKeyRef {
            UnregisterEventHotKey(ref)
            instantHotKeyRef = nil
        }
    }

    private func temporarilyBypassPrimaryHotKey(_ block: () -> Void) {
        if let ref = primaryHotKeyRef {
            UnregisterEventHotKey(ref)
            primaryHotKeyRef = nil
        }
        block()
        usleep(45_000)
        let id1 = EventHotKeyID(signature: hotKeySignature, id: 1)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_Semicolon),
            UInt32(cmdKey),
            id1,
            GetApplicationEventTarget(),
            0,
            &primaryHotKeyRef
        )
    }

    private func registerModalHotKeys() {
        unregisterModalHotKeys()

        let bindings: [(UInt32, Int, Int)] = [
            (10, kVK_Return, 0),
            (11, kVK_ANSI_KeypadEnter, 0),
            (12, kVK_Tab, 0),
            (13, kVK_Tab, shiftKey),
            (14, kVK_DownArrow, 0),
            (15, kVK_RightArrow, 0),
            (16, kVK_UpArrow, 0),
            (17, kVK_LeftArrow, 0),
            (18, kVK_Escape, 0),
            (19, kVK_ANSI_N, 0),
            (20, kVK_ANSI_Quote, cmdKey),
            (21, kVK_ANSI_1, 0),
            (22, kVK_ANSI_2, 0),
            (23, kVK_ANSI_3, 0),
            (24, kVK_ANSI_4, 0),
            (25, kVK_ANSI_5, 0),
            (26, kVK_ANSI_L, 0),
            (27, kVK_ANSI_H, 0),
            (28, kVK_ANSI_J, 0),
            (29, kVK_ANSI_K, 0),
            (30, kVK_Return, shiftKey),
            (31, kVK_ANSI_KeypadEnter, shiftKey),
            (32, kVK_ANSI_I, 0),
            (33, kVK_ANSI_A, 0),
            (34, kVK_ANSI_E, 0),
            (35, kVK_ANSI_Slash, shiftKey)
        ]

        for (id, keyCode, mods) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: hotKeySignature, id: id)
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                UInt32(mods),
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref = ref {
                modalHotKeyRefs.append(ref)
            }
        }
    }

    private func unregisterModalHotKeys() {
        for ref in modalHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        modalHotKeyRefs.removeAll()
    }

    // MARK: - HotKey Dispatch

    func handleHotKey(id: UInt32) {
        if isRunningBatch {
            return
        }
        // Ignore queued synthetic Cmd+; or hardware key-repeat bounces immediately following a batch run
        if (id == 1 || id == 2) && (CACurrentMediaTime() - batchFinishedAt < 0.65) {
            return
        }

        switch id {
        case 1:
            // Primary Cmd + ;
            if panel.isVisible, case .suggestions = state.mode {
                // Guard against any in-flight synthetic keystroke or hardware key-repeat bounce (< 140ms)
                guard CACurrentMediaTime() - pillShownAt > 0.14 else { return }
                // Second consecutive press of Cmd + ; -> immediately commit active suggestion!
                state.commitActive()
            } else {
                handlePrimaryTrigger()
            }
        case 2:
            // Cmd + Shift + ; -> Safe-calibrated batch auto-fix
            handleBatchAutoFixTrigger()
        case 10, 11:
            state.commitActive()
        case 12, 14, 15, 26, 28:
            state.advanceHighlight(forward: true)
        case 13, 16, 17, 27, 29:
            state.advanceHighlight(forward: false)
        case 18:
            dismissPill(collapseSelection: true)
        case 19, 20:
            skipToNextMisspelled()
        case 21...25:
            state.commitIndex(Int(id - 21))
        case 30, 31:
            state.commitActiveAndAdvance()
        case 32:
            state.ignoreCurrent()
        case 33:
            state.learnCurrent()
        case 34:
            state.startEditCurrent()
        case 35:
            state.onOpenHelp?()
        default:
            break
        }
    }

    // MARK: - Core Workflows

    private func handlePrimaryTrigger() {
        autoDismissWorkItem?.cancel()
        rebuildMenu()

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        targetPID = frontApp.processIdentifier
        targetAppScope = frontApp.bundleIdentifier ?? "pid-\(frontApp.processIdentifier)"

        guard AccessibilityBridge.shared.isTrusted else {
            _ = AccessibilityBridge.shared.promptForTrustIfNeeded()
            state.mode = .needsPermission
            pillShownAt = CACurrentMediaTime()
            registerModalHotKeys()
            panel.show(near: NSEvent.mouseLocation)
            installOutsideMonitors()
            return
        }

        savedCaretSnapshot = AccessibilityBridge.shared.captureCaretSnapshot(in: targetPID)

        let rawSelected = AccessibilityBridge.shared.selectMisspelledOrCurrentWord(
            in: targetPID,
            hadActiveSelectionFromSpellBar: hasUncollapsedSpellBarSelection,
            temporarilyBypassHotkey: { [weak self] work in
                self?.temporarilyBypassPrimaryHotKey(work)
            }
        )
        let selected = skipIgnoredWordsIfNeeded(initialSelection: rawSelected, from: targetPID)
        hasUncollapsedSpellBarSelection = (selected != nil)

        if selected == nil, let snapshot = savedCaretSnapshot {
            _ = AccessibilityBridge.shared.restoreCaretSnapshot(snapshot, replacedRange: nil, replacement: "")
            savedCaretSnapshot = nil
        }

        presentAnalysis(for: selected)
    }

    private func handleBatchAutoFixTrigger() {
        guard !isRunningBatch else { return }
        guard AccessibilityBridge.shared.isTrusted,
              let frontApp = NSWorkspace.shared.frontmostApplication else {
            handlePrimaryTrigger()
            return
        }
        isRunningBatch = true
        targetPID = frontApp.processIdentifier
        targetAppScope = frontApp.bundleIdentifier ?? "pid-\(frontApp.processIdentifier)"
        dismissPill(collapseSelection: false)
        unregisterPrimaryHotKeys()

        let savedPb = AccessibilityBridge.shared.snapshotPasteboard()

        var fixes: [BatchFixSummary] = []
        var skippedWords = Set<String>()
        let maxReplacements = 25
        let maxIterations = 35

        // 1. Select the initial misspelled word via Check Document Now (without Opt+Shift+Left clean-word fallback)
        var currentSelected = AccessibilityBridge.shared.selectMisspelledOrCurrentWord(
            in: targetPID,
            hadActiveSelectionFromSpellBar: hasUncollapsedSpellBarSelection,
            fallbackToWordLeftOfCaret: false,
            temporarilyBypassHotkey: { work in
                work()
            }
        )
        hasUncollapsedSpellBarSelection = false

        let axSupported = (AccessibilityBridge.shared.readSelectionAndBoundsViaAX(in: targetPID) != nil)

        // 2. Scan and replace safe high-confidence typos across the field
        for _ in 0..<maxIterations {
            guard let raw = currentSelected,
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                break
            }

            let selCtx = AccessibilityBridge.shared.readSelectionContext(in: targetPID, expectedSelection: raw)
            let analysis = SpellEngine.shared.analyze(
                raw,
                context: selCtx?.text,
                selectedRangeInContext: selCtx?.selectedRange
            )
            let coreLower = analysis.coreWord.lowercased()
            guard !coreLower.isEmpty else { break }

            if let safeFix = SpellEngine.shared.highConfidenceSuggestion(for: analysis, appScope: targetAppScope) {
                let finalReplacement = analysis.formattedReplacement(using: safeFix)
                AccessibilityBridge.shared.replaceSelectionAndWait(
                    with: finalReplacement,
                    previousSelection: raw,
                    in: targetPID
                )
                fixes.append(BatchFixSummary(from: analysis.coreWord, to: safeFix))

                if fixes.count >= maxReplacements {
                    break
                }

                // Advance to next misspelled word (paste already collapsed selection)
                currentSelected = AccessibilityBridge.shared.advanceToNextMisspelledWord(
                    in: targetPID,
                    collapseCurrentSelectionFirst: false,
                    allowCopyFallback: !axSupported,
                    temporarilyBypassHotkey: { work in
                        work()
                    }
                )
            } else {
                // If we encounter the same skipped word a second time, Check Document Now wrapped around
                if skippedWords.contains(coreLower) {
                    break
                }
                if analysis.isMisspelled {
                    skippedWords.insert(coreLower)
                } else {
                    break
                }

                // Collapse the skipped word selection to its right edge so Check Document Now advances past it
                currentSelected = AccessibilityBridge.shared.advanceToNextMisspelledWord(
                    in: targetPID,
                    collapseCurrentSelectionFirst: true,
                    allowCopyFallback: !axSupported,
                    temporarilyBypassHotkey: { work in
                        work()
                    }
                )
            }
        }

        // 3. Collapse selection to right edge so user can keep typing immediately
        AccessibilityBridge.shared.collapseSelectionToRightEdge()
        hasUncollapsedSpellBarSelection = false

        // 4. Restore original pasteboard contents and re-register global hotkeys after settling
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            AccessibilityBridge.shared.restorePasteboard(from: savedPb)
            self?.registerPrimaryHotKeys()
        }

        isRunningBatch = false
        batchFinishedAt = CACurrentMediaTime()

        // 5. Show summary toast pill
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil

        let anchor = AccessibilityBridge.shared.locateSelectionAnchor(for: targetPID)
        state.mode = .batchResult(fixes: fixes, skippedCount: skippedWords.count)
        pillShownAt = CACurrentMediaTime()
        panel.show(near: anchor)
        installOutsideMonitors()
        scheduleAutoDismiss(after: fixes.isEmpty ? 3.0 : 5.5)
    }

    private func skipToNextMisspelled() {
        guard targetPID != 0 else { return }
        let rawSelected = AccessibilityBridge.shared.advanceToNextMisspelledWord(
            in: targetPID,
            collapseCurrentSelectionFirst: true,
            temporarilyBypassHotkey: { [weak self] work in
                self?.temporarilyBypassPrimaryHotKey(work)
            }
        )
        let selected = skipIgnoredWordsIfNeeded(initialSelection: rawSelected, from: targetPID)
        hasUncollapsedSpellBarSelection = (selected != nil)
        if selected == nil, let snapshot = savedCaretSnapshot {
            _ = AccessibilityBridge.shared.restoreCaretSnapshot(snapshot, replacedRange: nil, replacement: "")
            savedCaretSnapshot = nil
        }
        presentAnalysis(for: selected)
    }

    private func skipIgnoredWordsIfNeeded(initialSelection: String?, from pid: pid_t) -> String? {
        var current = initialSelection
        var visitedSignatures = Set<String>()
        let maxSkips = 12

        for _ in 0..<maxSkips {
            guard let raw = current,
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let selCtx = AccessibilityBridge.shared.readSelectionContext(in: pid, expectedSelection: raw)
            let analysis = SpellEngine.shared.analyze(
                raw,
                context: selCtx?.text,
                selectedRangeInContext: selCtx?.selectedRange
            )
            let coreLower = analysis.coreWord.lowercased()
            if coreLower.isEmpty || !SpellEngine.shared.isIgnoredInSession(coreLower, appScope: targetAppScope) {
                return raw
            }

            let rangeLoc = AccessibilityBridge.shared.readSelectedTextRange(in: pid)?.location ?? -1
            let sig = "\(rangeLoc):\(coreLower)"
            if visitedSignatures.contains(sig) {
                return nil
            }
            visitedSignatures.insert(sig)

            current = AccessibilityBridge.shared.advanceToNextMisspelledWord(
                in: pid,
                collapseCurrentSelectionFirst: true,
                temporarilyBypassHotkey: { [weak self] work in
                    self?.temporarilyBypassPrimaryHotKey(work)
                }
            )
        }
        return nil
    }

    private func commitReplacementAndAdvance(_ chosenSuggestion: String) {
        guard targetPID != 0 else { return }
        let analysis = currentAnalysis
        let replacedRange = AccessibilityBridge.shared.readSelectedTextRange(in: targetPID)

        let finalReplacement: String
        if let analysis = analysis {
            finalReplacement = analysis.formattedReplacement(using: chosenSuggestion)
        } else {
            finalReplacement = chosenSuggestion
        }

        // Keep original caret snapshot adjusted for this fix's length delta
        savedCaretSnapshot = savedCaretSnapshot?.adjustingTextRange(
            replacedRange: replacedRange,
            replacementUTF16Length: finalReplacement.utf16.count
        )

        let savedPb = AccessibilityBridge.shared.snapshotPasteboard()
        AccessibilityBridge.shared.replaceSelectionAndWait(
            with: finalReplacement,
            previousSelection: analysis?.originalRaw ?? "",
            in: targetPID
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            AccessibilityBridge.shared.restorePasteboard(from: savedPb)
        }

        // Immediately jump to the next non-ignored misspelled word
        let rawNext = AccessibilityBridge.shared.advanceToNextMisspelledWord(
            in: targetPID,
            collapseCurrentSelectionFirst: false,
            temporarilyBypassHotkey: { [weak self] work in
                self?.temporarilyBypassPrimaryHotKey(work)
            }
        )
        let nextSelected = skipIgnoredWordsIfNeeded(initialSelection: rawNext, from: targetPID)
        hasUncollapsedSpellBarSelection = (nextSelected != nil)

        if let next = nextSelected {
            presentAnalysis(for: next)
        } else {
            if let snapshot = savedCaretSnapshot {
                _ = AccessibilityBridge.shared.restoreCaretSnapshot(snapshot, replacedRange: nil, replacement: "")
                savedCaretSnapshot = nil
            }
            presentAnalysis(for: nil)
        }
    }

    private func ignoreCurrentWord(_ word: String) {
        SpellEngine.shared.ignoreForSession(word, appScope: targetAppScope)
        rebuildMenu()
        advanceAfterIgnoringOrLearning()
    }

    private func learnCurrentWord(_ word: String) {
        SpellEngine.shared.learnWord(word, appScope: targetAppScope)
        rebuildMenu()
        advanceAfterIgnoringOrLearning()
    }

    private func advanceAfterIgnoringOrLearning() {
        guard targetPID != 0 else {
            dismissPill(collapseSelection: true)
            return
        }
        let rawNext = AccessibilityBridge.shared.advanceToNextMisspelledWord(
            in: targetPID,
            collapseCurrentSelectionFirst: true,
            temporarilyBypassHotkey: { [weak self] work in
                self?.temporarilyBypassPrimaryHotKey(work)
            }
        )
        let nextSelected = skipIgnoredWordsIfNeeded(initialSelection: rawNext, from: targetPID)
        hasUncollapsedSpellBarSelection = (nextSelected != nil)

        if let next = nextSelected {
            presentAnalysis(for: next)
        } else {
            if let snapshot = savedCaretSnapshot {
                _ = AccessibilityBridge.shared.restoreCaretSnapshot(snapshot, replacedRange: nil, replacement: "")
                savedCaretSnapshot = nil
            }
            presentAnalysis(for: nil)
        }
    }

    private func presentAnalysis(for rawSelected: String?) {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil

        let anchor = AccessibilityBridge.shared.locateSelectionAnchor(for: targetPID)
        lastAnchor = anchor

        guard let raw = rawSelected, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state.mode = .cleanWord("")
            pillShownAt = CACurrentMediaTime()
            registerModalHotKeys()
            panel.show(near: anchor)
            installOutsideMonitors()
            scheduleAutoDismiss(after: 3.0)
            return
        }

        let selCtx = AccessibilityBridge.shared.readSelectionContext(in: targetPID, expectedSelection: raw)
        let analysis = SpellEngine.shared.analyze(
            raw,
            context: selCtx?.text,
            selectedRangeInContext: selCtx?.selectedRange
        )
        currentAnalysis = analysis

        if !analysis.suggestions.isEmpty {
            state.activeIndex = 0
            state.mode = .suggestions(analysis)
            pillShownAt = CACurrentMediaTime()
            registerModalHotKeys()
            panel.show(near: anchor)
            installOutsideMonitors()
        } else {
            state.activeIndex = 0
            state.mode = .cleanWord(analysis.coreWord, isMisspelled: analysis.isMisspelled)
            pillShownAt = CACurrentMediaTime()
            registerModalHotKeys()
            panel.show(near: anchor)
            installOutsideMonitors()
            if !analysis.isMisspelled {
                scheduleAutoDismiss(after: 3.0)
            }
        }
    }

    private func commitReplacement(_ chosenSuggestion: String) {
        let analysis = currentAnalysis
        let caretSnapshot = savedCaretSnapshot
        let replacedRange = AccessibilityBridge.shared.readSelectedTextRange(in: targetPID)
        hasUncollapsedSpellBarSelection = false
        dismissPill(collapseSelection: false)

        let finalReplacement: String
        if let analysis = analysis {
            finalReplacement = analysis.formattedReplacement(using: chosenSuggestion)
        } else {
            finalReplacement = chosenSuggestion
        }

        AccessibilityBridge.shared.replaceSelection(
            with: finalReplacement,
            in: targetPID,
            previousSelection: analysis?.originalRaw,
            restoreCaret: caretSnapshot,
            replacedRange: replacedRange
        )
    }

    private func enterEditMode(for word: String) {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        unregisterModalHotKeys()
        removeKeySwallowTap()
        if let m = outsideKeyMonitor {
            NSEvent.removeMonitor(m)
            outsideKeyMonitor = nil
        }

        state.editText = ""
        state.mode = .editing(originalWord: word)
        pillShownAt = CACurrentMediaTime()
        panel.beginKeyEdit(near: lastAnchor)
    }

    private func finishCustomEdit(typedText: String, advance: Bool) {
        let trimmed = typedText.trimmingCharacters(in: .whitespacesAndNewlines)
        panel.endKeyEdit()
        panel.orderOut(nil)
        ensureTargetAppFrontmostAndRun { [weak self] in
            guard let self = self else { return }
            if trimmed.isEmpty {
                if advance {
                    self.skipToNextMisspelled()
                } else {
                    self.dismissPill(collapseSelection: true)
                }
            } else if advance {
                self.commitReplacementAndAdvance(trimmed)
            } else {
                self.commitReplacement(trimmed)
            }
        }
    }

    private func cancelCustomEdit() {
        panel.endKeyEdit()
        panel.orderOut(nil)
        ensureTargetAppFrontmostAndRun { [weak self] in
            self?.dismissPill(collapseSelection: true)
        }
    }

    private func ensureTargetAppFrontmostAndRun(_ work: @escaping @MainActor () -> Void) {
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
        if !isFrontmost, targetPID != 0 {
            NSRunningApplication(processIdentifier: targetPID)?.activate()
        }
        let delay: TimeInterval = isFrontmost ? 0.02 : 0.08
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Task { @MainActor in
                work()
            }
        }
    }

    func dismissPill(collapseSelection: Bool = false) {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        unregisterModalHotKeys()
        removeOutsideMonitors()
        state.mode = .hidden
        currentAnalysis = nil
        let caretToRestore = savedCaretSnapshot
        savedCaretSnapshot = nil
        panel.endKeyEdit()
        panel.orderOut(nil)

        if collapseSelection && hasUncollapsedSpellBarSelection {
            hasUncollapsedSpellBarSelection = false
            if let snapshot = caretToRestore,
               AccessibilityBridge.shared.restoreCaretSnapshot(snapshot, replacedRange: nil, replacement: "") {
                return
            }
            AccessibilityBridge.shared.collapseSelectionToRightEdge()
        }
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        autoDismissWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.dismissPill(collapseSelection: true)
        }
        autoDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func installOutsideMonitors() {
        removeOutsideMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.hasUncollapsedSpellBarSelection = false
                self?.dismissPill(collapseSelection: false)
            }
        }

        // Only allow typing to dismiss passive batch-result toasts; while a misspelled word is
        // highlighted in modal review (.suggestions / .cleanWord), swallow stray keys so typing
        // never accidentally overwrites the highlighted word in the underlying app.
        if case .batchResult = state.mode {
            outsideKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self,
                          !self.isRunningBatch,
                          CACurrentMediaTime() - self.pillShownAt > 0.20,
                          CACurrentMediaTime() - self.batchFinishedAt > 0.40 else { return }
                    self.hasUncollapsedSpellBarSelection = false
                    self.dismissPill(collapseSelection: false)
                }
            }
        } else {
            installKeySwallowTap()
        }
    }

    private func installKeySwallowTap() {
        removeKeySwallowTap()
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: modalKeySwallowTapCallback,
            userInfo: nil
        ) {
            Self.sharedKeySwallowTap = tap
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            keySwallowRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func removeKeySwallowTap() {
        if let tap = Self.sharedKeySwallowTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            Self.sharedKeySwallowTap = nil
        }
        if let source = keySwallowRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keySwallowRunLoopSource = nil
        }
    }

    private func removeOutsideMonitors() {
        removeKeySwallowTap()
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let m = outsideKeyMonitor {
            NSEvent.removeMonitor(m)
            outsideKeyMonitor = nil
        }
    }
}

// MARK: - Application Entry Point

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let prefs = UserDefaults.standard
        for key in [
            "NSAutomaticTextCompletionEnabled",
            "NSAutomaticInlinePredictionEnabled",
            "WebAutomaticTextReplacementEnabled",
            "NSAllowsCharacterPickerTouchBarItem",
            "NSAutomaticSpellingCorrectionEnabled",
            "NSAutomaticTextReplacementEnabled",
            "NSAutomaticQuoteSubstitutionEnabled",
            "NSAutomaticDashSubstitutionEnabled",
            "NSAutomaticDataDetectionEnabled",
            "NSAutomaticLinkDetectionEnabled"
        ] {
            prefs.set(false, forKey: key)
        }
        Task { @MainActor in
            SpellBarController.shared.setup()
        }
    }
}

@main
struct SpellBarMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
