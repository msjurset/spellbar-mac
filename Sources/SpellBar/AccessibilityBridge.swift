import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

public struct PasteboardSnapshotItem {
    public let typesAndData: [(NSPasteboard.PasteboardType, Data)]
}

public struct CaretSnapshot {
    public let pid: pid_t
    public let focusedElement: AXUIElement
    public let textRange: CFRange?
    public let markerElement: AXUIElement?
    public let markerRange: CFTypeRef?

    public func adjustingTextRange(replacedRange: CFRange?, replacementUTF16Length: Int) -> CaretSnapshot {
        guard let original = textRange, let rep = replacedRange else { return self }
        let adjusted = AccessibilityBridge.adjustedCaretRange(
            originalCaret: original,
            replacedRange: rep,
            replacementUTF16Length: replacementUTF16Length
        )
        return CaretSnapshot(
            pid: pid,
            focusedElement: focusedElement,
            textRange: adjusted,
            markerElement: markerElement,
            markerRange: markerRange
        )
    }
}

public final class AccessibilityBridge {
    public static let shared = AccessibilityBridge()

    /// Caches the most recent valid Quartz screen rect of the selected word.
    private var lastKnownWordQuartzRect: CGRect?
    private var cachedCheckMenuItem: (pid: pid_t, element: AXUIElement)?
    private var cachedPasteMenuItem: (pid: pid_t, element: AXUIElement)?
    private var manualAXEnabledPIDs = Set<pid_t>()

    public init() {
        debugLog("AccessibilityBridge initialized. isTrusted=\(AXIsProcessTrusted())")
    }

    public func debugLog(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        let path = "/tmp/spellbar-debug.log"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: path),
               let fh = FileHandle(forWritingAtPath: path) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    // MARK: - Permissions

    public var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public func promptForTrustIfNeeded() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - On-Demand Accessibility Activation

    /// Enables `AXManualAccessibility` on demand for the target app without setting `AXEnhancedUserInterface`
    /// (which would otherwise trigger heavy screen-reader DOM sync in Gmail/Chrome).
    public func ensureManualAccessibility(for pid: pid_t) {
        guard !manualAXEnabledPIDs.contains(pid) else { return }
        manualAXEnabledPIDs.insert(pid)
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: - Target App & Word Selection

    /// Triggers native "Check Document Now" (`Cmd + ;`) ONCE to highlight the nearest red-squiggly word.
    /// Only falls back to `Opt + Shift + Left` if `Check Document Now` produced zero selection and `fallbackToWordLeftOfCaret` is true.
    public func selectMisspelledOrCurrentWord(
        in pid: pid_t,
        hadActiveSelectionFromSpellBar: Bool,
        fallbackToWordLeftOfCaret: Bool = true,
        temporarilyBypassHotkey: (() -> Void) -> Void
    ) -> String? {
        lastKnownWordQuartzRect = nil
        ensureManualAccessibility(for: pid)

        // If SpellBar previously highlighted a word that was dismissed, collapse it first
        if hadActiveSelectionFromSpellBar {
            collapseSelectionToRightEdge()
            for _ in 0..<5 {
                usleep(12_000)
                let cur = readSelectionAndBoundsViaAX(in: pid)?.text ?? ""
                if cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    break
                }
            }
        }

        // 1. Trigger native Check Document Now ONCE
        let menuTriggered = triggerCheckDocumentNowMenuItem(in: pid)
        if !menuTriggered {
            temporarilyBypassHotkey {
                postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_Semicolon), flags: .maskCommand)
            }
        }

        // Poll up to 180ms for Chrome's Blink renderer IPC to highlight the red-squiggly word
        for _ in 0..<12 {
            usleep(15_000)
            if let (axText, axRect) = readSelectionAndBoundsViaAX(in: pid),
               !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let r = axRect {
                    lastKnownWordQuartzRect = r
                }
                return axText
            }
        }

        // Try pasteboard copy once in case the app does not expose AX text attributes
        if let copied = copySelectedTextPreservingPasteboard(),
           !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let (_, axRect) = readSelectionAndBoundsViaAX(in: pid), let r = axRect {
                lastKnownWordQuartzRect = r
            }
            return copied
        }

        // Direct AX document spell scan fallback (for apps without a standard Edit menu like JrnlBar)
        if let axMisspelled = scanAndSelectNextMisspelledViaAX(in: pid, fromCurrentCaret: true) {
            return axMisspelled
        }

        guard fallbackToWordLeftOfCaret else {
            return nil
        }

        // 2. ONLY if nothing at all is selected: select the single word immediately to the left of the caret
        let currentAXText = readSelectionAndBoundsViaAX(in: pid)?.text ?? ""
        if currentAXText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            postKeyStroke(keyCode: CGKeyCode(kVK_LeftArrow), flags: [.maskAlternate, .maskShift])

            for _ in 0..<8 {
                usleep(15_000)
                if let (axText, axRect) = readSelectionAndBoundsViaAX(in: pid),
                   !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let r = axRect {
                        lastKnownWordQuartzRect = r
                    }
                    return axText
                }
            }

            if let copied = copySelectedTextPreservingPasteboard(),
               !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return copied
            }
        }

        return nil
    }

    /// Advances to the next misspelled word in the active field (`Cmd + ;` again).
    public func advanceToNextMisspelledWord(
        in pid: pid_t,
        collapseCurrentSelectionFirst: Bool = false,
        allowCopyFallback: Bool = true,
        temporarilyBypassHotkey: (() -> Void) -> Void
    ) -> String? {
        let beforeText = readSelectionAndBoundsViaAX(in: pid)?.text

        if collapseCurrentSelectionFirst {
            collapseSelectionToRightEdge()
            for _ in 0..<6 {
                usleep(12_000)
                let cur = readSelectionAndBoundsViaAX(in: pid)?.text ?? ""
                if cur.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    break
                }
            }
            usleep(20_000)
        }

        let menuTriggered = triggerCheckDocumentNowMenuItem(in: pid)
        if !menuTriggered {
            temporarilyBypassHotkey {
                postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_Semicolon), flags: .maskCommand)
            }
        }

        for _ in 0..<12 {
            usleep(15_000)
            if let (axText, axRect) = readSelectionAndBoundsViaAX(in: pid),
               !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let r = axRect {
                    lastKnownWordQuartzRect = r
                }
                if collapseCurrentSelectionFirst || axText != beforeText {
                    return axText
                }
            }
        }

        if let (axText, axRect) = readSelectionAndBoundsViaAX(in: pid),
           !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let r = axRect {
                lastKnownWordQuartzRect = r
            }
            return axText
        }

        if allowCopyFallback,
           let copied = copySelectedTextPreservingPasteboard(),
           !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return copied
        }

        // Direct AX document spell scan fallback for accessory / menu-bar-less apps
        if let axMisspelled = scanAndSelectNextMisspelledViaAX(in: pid, fromCurrentCaret: true) {
            return axMisspelled
        }

        return nil
    }

    // MARK: - Transient Pasteboard Metadata Types

    public static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let autoGeneratedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    public static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Writes `string` to the pasteboard marked with transient/autogenerated metadata
    /// so clipboard history managers (Raycast, Alfred, Maccy, Paste, 1Password) ignore it.
    public func writeTransientString(_ string: String, to pb: NSPasteboard = .general) {
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        item.setData(Data(), forType: AccessibilityBridge.transientPasteboardType)
        item.setData(Data(), forType: AccessibilityBridge.autoGeneratedPasteboardType)
        item.setData(Data(), forType: AccessibilityBridge.concealedPasteboardType)
        pb.writeObjects([item])
    }

    /// Replaces the currently selected text directly via macOS Accessibility API (`kAXSelectedTextAttribute`).
    /// Used only for native AppKit/Cocoa apps (skipped for Chromium browsers where `kAXSelectedTextAttribute`
    /// returns `.success` without mutating `<input>` DOM values).
    @discardableResult
    public func replaceSelectionDirectViaAX(with replacement: String, in pid: pid_t) -> Bool {
        guard pid > 0 else { return false }

        if let app = NSRunningApplication(processIdentifier: pid),
           let bundleID = app.bundleIdentifier {
            let chromiumBundles: Set<String> = [
                "com.google.Chrome",
                "com.google.Chrome.canary",
                "com.brave.Browser",
                "com.microsoft.edgemac",
                "company.thebrowser.Browser",
                "org.chromium.Chromium"
            ]
            if chromiumBundles.contains(bundleID) {
                debugLog("replaceSelectionDirectViaAX skipped for Chromium bundle \(bundleID) (using Cmd+V paste)")
                return false
            }
        }

        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            debugLog("replaceSelectionDirectViaAX: no focused element for pid=\(pid)")
            return false
        }

        let focusedElem = focused as! AXUIElement

        var beforeValRef: CFTypeRef?
        AXUIElementCopyAttributeValue(focusedElem, kAXValueAttribute as CFString, &beforeValRef)
        let beforeValue = beforeValRef as? String

        var isSelSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(focusedElem, kAXSelectedTextAttribute as CFString, &isSelSettable) == .success,
           isSelSettable.boolValue {
            if AXUIElementSetAttributeValue(focusedElem, kAXSelectedTextAttribute as CFString, replacement as CFTypeRef) == .success {
                usleep(15_000)
                var afterValRef: CFTypeRef?
                AXUIElementCopyAttributeValue(focusedElem, kAXValueAttribute as CFString, &afterValRef)
                if let beforeValue, let afterValue = afterValRef as? String, beforeValue != afterValue {
                    debugLog("replaceSelectionDirectViaAX succeeded via kAXSelectedTextAttribute")
                    return true
                }
            }
        }

        debugLog("replaceSelectionDirectViaAX fell through for pid=\(pid)")
        return false
    }

    /// Collapses an active selection to its right edge so the caret returns to normal typing position.
    public func collapseSelectionToRightEdge() {
        postKeyStroke(keyCode: CGKeyCode(kVK_RightArrow), flags: [])
    }

    /// Replaces the currently highlighted selection in the active app, optionally restoring
    /// the caret back to `restoreCaret` (adjusted for any length delta of the replacement).
    public func replaceSelection(
        with replacement: String,
        in pid: pid_t = 0,
        previousSelection: String? = nil,
        restoreCaret: CaretSnapshot? = nil,
        replacedRange: CFRange? = nil
    ) {
        debugLog("replaceSelection called: replacement='\(replacement)' pid=\(pid) isTrusted=\(AXIsProcessTrusted())")
        if pid > 0 && replaceSelectionDirectViaAX(with: replacement, in: pid) {
            if let snapshot = restoreCaret {
                restoreCaretSnapshot(snapshot, replacedRange: replacedRange, replacement: replacement)
            }
            return
        }

        let pb = NSPasteboard.general
        let saved = snapshotPasteboard(pb)

        writeTransientString(replacement, to: pb)

        usleep(15_000)
        postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        debugLog("replaceSelection posted Cmd+V for replacement='\(replacement)'")

        if let snapshot = restoreCaret {
            DispatchQueue.global(qos: .userInteractive).async {
                if let prev = previousSelection, !prev.isEmpty, pid > 0 {
                    for _ in 0..<12 {
                        usleep(15_000)
                        let current = self.readSelectionAndBoundsViaAX(in: pid)?.text ?? ""
                        if current.isEmpty || current != prev {
                            break
                        }
                    }
                    usleep(20_000)
                } else {
                    usleep(110_000)
                }
                self.restoreCaretSnapshot(snapshot, replacedRange: replacedRange, replacement: replacement)
            }
        }

        // Restore original clipboard after target app processes paste
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            self.restorePasteboard(pb, from: saved)
        }
    }

    // MARK: - Caret Snapshot & Restore

    /// Captures the user's current caret position in the focused text element before SpellBar moves selection.
    public func captureCaretSnapshot(in pid: pid_t) -> CaretSnapshot? {
        guard pid > 0 else { return nil }
        ensureManualAccessibility(for: pid)

        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let focusedElem = focused as! AXUIElement

        var capturedRange: CFRange?
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var cfRange = CFRange()
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange) {
                capturedRange = cfRange
            }
        }

        // Capture AXSelectedTextMarkerRange as fallback for web contenteditable elements (e.g. Chrome/Safari)
        var capturedMarkerElem: AXUIElement?
        var capturedMarkerRange: CFTypeRef?
        if capturedRange == nil {
            var candidates: [AXUIElement] = [focusedElem]
            var curr = focusedElem
            for _ in 0..<8 {
                var parentRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(curr, kAXParentAttribute as CFString, &parentRef) == .success,
                      let parent = parentRef else { break }
                let parentElem = parent as! AXUIElement
                var roleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(parentElem, kAXRoleAttribute as CFString, &roleRef) == .success,
                   let role = roleRef as? String,
                   role == "AXWebArea" {
                    candidates.append(parentElem)
                    break
                }
                curr = parentElem
            }
            for elem in candidates {
                var markerRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, "AXSelectedTextMarkerRange" as CFString, &markerRef) == .success,
                   let marker = markerRef {
                    capturedMarkerElem = elem
                    capturedMarkerRange = marker
                    break
                }
            }
        }

        guard capturedRange != nil || capturedMarkerRange != nil else {
            return nil
        }

        return CaretSnapshot(
            pid: pid,
            focusedElement: focusedElem,
            textRange: capturedRange,
            markerElement: capturedMarkerElem,
            markerRange: capturedMarkerRange
        )
    }

    /// A bounded text window around the active selection, used for contextual grammar checking.
    public struct SelectionContext: Sendable {
        public let text: String
        public let selectedRange: NSRange

        public init(text: String, selectedRange: NSRange) {
            self.text = text
            self.selectedRange = selectedRange
        }
    }

    /// Reads the current `kAXSelectedTextRangeAttribute` (`CFRange`) of the focused element in `pid`.
    public func readSelectedTextRange(in pid: pid_t) -> CFRange? {
        guard pid > 0 else { return nil }
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let focusedElem = focused as! AXUIElement
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focusedElem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeVal = rangeRef,
           CFGetTypeID(rangeVal) == AXValueGetTypeID() {
            var cfRange = CFRange()
            if AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange) {
                return cfRange
            }
        }
        return nil
    }

    /// Reads a bounded surrounding paragraph/window from the focused element's `kAXValueAttribute`
    /// along with the selection's UTF-16 `NSRange` within that window, so `SpellEngine` can evaluate
    /// contextual grammar suggestions (e.g. `"some thing"` -> `"something"`).
    public func readSelectionContext(in pid: pid_t, expectedSelection: String? = nil) -> SelectionContext? {
        guard pid > 0 else { return nil }
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let focusedElem = focused as! AXUIElement

        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElem, kAXValueAttribute as CFString, &valRef) == .success,
              let fullText = valRef as? String,
              !fullText.isEmpty else {
            return nil
        }

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeVal = rangeRef,
              CFGetTypeID(rangeVal) == AXValueGetTypeID() else {
            return nil
        }
        var cfRange = CFRange()
        guard AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange),
              cfRange.location >= 0,
              cfRange.length > 0 else {
            return nil
        }

        let nsFull = fullText as NSString
        let totalLen = nsFull.length
        guard cfRange.location + cfRange.length <= totalLen else { return nil }

        // Snap to paragraph/newline boundaries within ±300 UTF-16 code units of the selection
        let maxPadding = 300
        let rawStart = max(0, cfRange.location - maxPadding)
        let rawEnd = min(totalLen, cfRange.location + cfRange.length + maxPadding)

        let beforeRange = NSRange(location: rawStart, length: cfRange.location - rawStart)
        let prevNewline = nsFull.rangeOfCharacter(from: .newlines, options: .backwards, range: beforeRange)
        let windowStart = (prevNewline.location != NSNotFound) ? NSMaxRange(prevNewline) : rawStart

        let selEnd = cfRange.location + cfRange.length
        let afterRange = NSRange(location: selEnd, length: rawEnd - selEnd)
        let nextNewline = nsFull.rangeOfCharacter(from: .newlines, options: [], range: afterRange)
        let windowEnd = (nextNewline.location != NSNotFound) ? nextNewline.location : rawEnd

        guard windowEnd > windowStart else { return nil }
        let windowText = nsFull.substring(with: NSRange(location: windowStart, length: windowEnd - windowStart))
        let localRange = NSRange(location: cfRange.location - windowStart, length: cfRange.length)

        if let expected = expectedSelection {
            let actual = (windowText as NSString).substring(with: localRange)
            if actual != expected {
                return nil
            }
        }

        return SelectionContext(text: windowText, selectedRange: localRange)
    }

    /// Pure calculation of the restored caret position after replacing `replacedRange` with text of `replacementUTF16Length`.
    public static func adjustedCaretRange(
        originalCaret: CFRange,
        replacedRange: CFRange,
        replacementUTF16Length: Int,
        maxLength: Int? = nil
    ) -> CFRange {
        let repStart = replacedRange.location
        let repEnd = replacedRange.location + replacedRange.length
        let delta = replacementUTF16Length - replacedRange.length

        var targetLocation: Int
        if originalCaret.location >= repEnd {
            targetLocation = originalCaret.location + delta
        } else if originalCaret.location <= repStart {
            targetLocation = originalCaret.location
        } else {
            // Original caret was strictly inside the replaced word; keep it right after the fixed word
            targetLocation = repStart + replacementUTF16Length
        }

        targetLocation = max(0, targetLocation)
        if let maxLen = maxLength {
            targetLocation = min(targetLocation, max(0, maxLen))
        }
        return CFRange(location: targetLocation, length: 0)
    }

    /// Restores the caret back to its pre-SpellBar position via Accessibility APIs (never sends synthetic keys).
    @discardableResult
    public func restoreCaretSnapshot(
        _ snapshot: CaretSnapshot,
        replacedRange: CFRange?,
        replacement: String
    ) -> Bool {
        let appElem = AXUIElementCreateApplication(snapshot.pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return false
        }
        let currentFocused = focused as! AXUIElement
        guard CFEqual(currentFocused, snapshot.focusedElement) else {
            debugLog("restoreCaretSnapshot skipped: focused element changed")
            return false
        }

        if let originalRange = snapshot.textRange {
            var isSettable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(currentFocused, kAXSelectedTextRangeAttribute as CFString, &isSettable) == .success,
               isSettable.boolValue {
                var maxLen: Int? = nil
                var numCharsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(currentFocused, kAXNumberOfCharactersAttribute as CFString, &numCharsRef) == .success,
                   let count = numCharsRef as? Int {
                    maxLen = count
                } else {
                    var valRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(currentFocused, kAXValueAttribute as CFString, &valRef) == .success,
                       let str = valRef as? String {
                        maxLen = str.utf16.count
                    }
                }

                var targetRange: CFRange
                if let repRange = replacedRange {
                    targetRange = Self.adjustedCaretRange(
                        originalCaret: originalRange,
                        replacedRange: repRange,
                        replacementUTF16Length: replacement.utf16.count,
                        maxLength: maxLen
                    )
                } else {
                    let clamped = maxLen.map { min(originalRange.location, max(0, $0)) } ?? max(0, originalRange.location)
                    targetRange = CFRange(location: clamped, length: 0)
                }

                if let axVal = AXValueCreate(.cfRange, &targetRange) {
                    let status = AXUIElementSetAttributeValue(currentFocused, kAXSelectedTextRangeAttribute as CFString, axVal)
                    if status == .success {
                        debugLog("restoreCaretSnapshot succeeded via kAXSelectedTextRangeAttribute -> loc=\(targetRange.location)")
                        return true
                    }
                }
            }
        }

        if let markerElem = snapshot.markerElement, let markerRange = snapshot.markerRange {
            var isSettable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(markerElem, "AXSelectedTextMarkerRange" as CFString, &isSettable) == .success,
               isSettable.boolValue {
                let status = AXUIElementSetAttributeValue(markerElem, "AXSelectedTextMarkerRange" as CFString, markerRange)
                if status == .success {
                    debugLog("restoreCaretSnapshot succeeded via AXSelectedTextMarkerRange")
                    return true
                }
            }
        }

        debugLog("restoreCaretSnapshot fell through (element does not support AX caret restore)")
        return false
    }

    /// Replaces the active selection immediately without scheduling pasteboard restoration (used during batch auto-fix passes).
    public func replaceSelectionDirect(with replacement: String, in pid: pid_t = 0) {
        if pid > 0 && replaceSelectionDirectViaAX(with: replacement, in: pid) {
            return
        }

        let pb = NSPasteboard.general
        writeTransientString(replacement, to: pb)

        usleep(15_000)
        postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
    }

    /// Replaces the active selection and waits for the target application to process the change before returning.
    public func replaceSelectionAndWait(with replacement: String, previousSelection: String, in pid: pid_t) {
        if pid > 0 && replaceSelectionDirectViaAX(with: replacement, in: pid) {
            // Direct AX replacement succeeded with zero clipboard interaction.
            usleep(25_000)
            return
        }

        let pb = NSPasteboard.general
        writeTransientString(replacement, to: pb)

        usleep(15_000)
        postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)

        for _ in 0..<12 {
            usleep(15_000)
            let current = readSelectionAndBoundsViaAX(in: pid)?.text ?? ""
            if current.isEmpty || current != previousSelection {
                break
            }
        }

        // Allow web editor DOM and spellcheck markers to settle after paste
        usleep(65_000)
    }

    // MARK: - AX Selection & Exact Word Screen Bounds

    /// Reads both the selected text and its exact Quartz screen rectangle using `AXSelectedTextMarkerRange` (Chrome/WebKit)
    /// and `kAXSelectedTextRangeAttribute` (Standard AppKit/Electron).
    public func readSelectionAndBoundsViaAX(in pid: pid_t) -> (text: String, rect: CGRect?)? {
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }

        // Build candidate elements: the focused element itself, plus any ancestor AXWebArea
        var candidates: [AXUIElement] = [focused as! AXUIElement]
        var curr: AXUIElement = focused as! AXUIElement
        for _ in 0..<8 {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(curr, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef else {
                break
            }
            let parentElem = parent as! AXUIElement
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(parentElem, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == "AXWebArea" {
                candidates.append(parentElem)
                break
            }
            curr = parentElem
        }

        var foundText: String?
        var foundRect: CGRect?

        for elem in candidates {
            // Method 1: AXSelectedTextMarkerRange (Chrome / Safari contenteditable & DOM inputs)
            var markerRangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(elem, "AXSelectedTextMarkerRange" as CFString, &markerRangeRef) == .success,
               let markerRange = markerRangeRef {
                if foundText == nil {
                    var strRef: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        elem,
                        "AXStringForTextMarkerRange" as CFString,
                        markerRange,
                        &strRef
                    ) == .success,
                       let s = strRef as? String,
                       !s.isEmpty {
                        foundText = s
                    }
                }
                if foundRect == nil {
                    var boundsRef: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        elem,
                        "AXBoundsForTextMarkerRange" as CFString,
                        markerRange,
                        &boundsRef
                    ) == .success,
                       let boundsVal = boundsRef,
                       CFGetTypeID(boundsVal) == AXValueGetTypeID() {
                        var r = CGRect.zero
                        if AXValueGetValue(boundsVal as! AXValue, .cgRect, &r),
                           isValidScreenRect(r) {
                            foundRect = r
                        }
                    }
                }
            }

            // Method 2: Standard kAXSelectedTextAttribute + kAXSelectedTextRangeAttribute -> kAXBoundsForRangeParameterizedAttribute
            if foundText == nil {
                var selTextRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXSelectedTextAttribute as CFString, &selTextRef) == .success,
                   let s = selTextRef as? String,
                   !s.isEmpty {
                    foundText = s
                }
            }

            if foundRect == nil {
                var rangeRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
                   let rangeVal = rangeRef {
                    var boundsRef: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        elem,
                        kAXBoundsForRangeParameterizedAttribute as CFString,
                        rangeVal,
                        &boundsRef
                    ) == .success,
                       let boundsVal = boundsRef,
                       CFGetTypeID(boundsVal) == AXValueGetTypeID() {
                        var r = CGRect.zero
                        if AXValueGetValue(boundsVal as! AXValue, .cgRect, &r),
                           isValidScreenRect(r) {
                            foundRect = r
                        }
                    }
                }
            }

            if foundText != nil && foundRect != nil {
                break
            }
        }

        if let text = foundText {
            return (text, foundRect)
        }
        return nil
    }

    private func isValidScreenRect(_ r: CGRect) -> Bool {
        guard !r.isNull, !r.isInfinite else { return false }
        guard r.origin.x > 1, r.origin.y > 1 else { return false }
        return r.width >= 2 && r.height >= 6 && r.height < 200
    }

    // MARK: - Screen Coordinates for Floating Pill

    /// Determines the best screen coordinate (in AppKit bottom-left screen space) directly under the selected word.
    public func locateSelectionAnchor(for pid: pid_t) -> NSPoint {
        // 1. Use cached word rect from the selection step if valid
        if let cached = lastKnownWordQuartzRect, isValidScreenRect(cached) {
            return quartzRectToAppKitAnchor(cached)
        }

        // 2. Query live selection bounds via AXSelectedTextMarkerRange / AXBoundsForRange
        if let (_, rect) = readSelectionAndBoundsViaAX(in: pid),
           let validRect = rect,
           isValidScreenRect(validRect) {
            return quartzRectToAppKitAnchor(validRect)
        }

        // 3. Fallback to the focused element's frame (input / textarea / editor box)
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let elem = focused as! AXUIElement
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
               AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let posVal = posRef,
               let sizeVal = sizeRef {
                var pt = CGPoint.zero
                var sz = CGSize.zero
                if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
                   AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz),
                   pt != .zero,
                   sz.height > 0 && sz.height < 500 {
                    // Place near the top-left / middle of the text editor box
                    let anchorRect = CGRect(x: pt.x + 16, y: pt.y + min(sz.height, 42), width: min(sz.width, 200), height: 22)
                    return quartzRectToAppKitAnchor(anchorRect)
                }
            }
        }

        // 4. Fallback to frontmost window center-top if all element queries fail
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let win = winRef {
            let winElem = win as! AXUIElement
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(winElem, kAXPositionAttribute as CFString, &posRef) == .success,
               AXUIElementCopyAttributeValue(winElem, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let posVal = posRef,
               let sizeVal = sizeRef {
                var pt = CGPoint.zero
                var sz = CGSize.zero
                if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
                   AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz),
                   sz.width > 0 {
                    let rect = CGRect(x: pt.x + sz.width * 0.35, y: pt.y + sz.height * 0.35, width: 100, height: 24)
                    return quartzRectToAppKitAnchor(rect)
                }
            }
        }

        let mouse = NSEvent.mouseLocation
        return NSPoint(x: mouse.x, y: mouse.y - 12)
    }

    private func quartzRectToAppKitAnchor(_ quartzRect: CGRect) -> NSPoint {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 1080
        let appKitBottomY = primaryScreenHeight - quartzRect.origin.y - quartzRect.size.height
        return NSPoint(x: quartzRect.origin.x, y: appKitBottomY)
    }

    // MARK: - Menu Item Trigger ("Check Document Now")

    private func triggerCheckDocumentNowMenuItem(in pid: pid_t) -> Bool {
        if let cached = cachedCheckMenuItem, cached.pid == pid {
            if AXUIElementPerformAction(cached.element, kAXPressAction as CFString) == .success {
                return true
            }
            cachedCheckMenuItem = nil
        }

        let appElem = AXUIElementCreateApplication(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }

        if let item = findMenuItem(titled: "Check Document Now", in: (menuBar as! AXUIElement), depth: 0) {
            cachedCheckMenuItem = (pid, item)
            return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
        }
        return false
    }

    private func findMenuItem(titled targetTitle: String, in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth < 8 else { return nil }

        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success,
           let title = titleRef as? String {
            if title == targetTitle || title.hasPrefix("Check Document Now") {
                return element
            }
            if depth == 1 && title != "Edit" && !title.isEmpty {
                return nil
            }
            if depth == 3 && title != "Spelling and Grammar" && !title.isEmpty {
                return nil
            }
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }

        for child in children {
            if let found = findMenuItem(titled: targetTitle, in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private func triggerPasteMenuItem(in pid: pid_t) -> Bool {
        if let cached = cachedPasteMenuItem, cached.pid == pid {
            var enRef: CFTypeRef?
            let enOk = (AXUIElementCopyAttributeValue(cached.element, kAXEnabledAttribute as CFString, &enRef) == .success)
                && ((enRef as? Bool) ?? true)
            if enOk && AXUIElementPerformAction(cached.element, kAXPressAction as CFString) == .success {
                return true
            }
            cachedPasteMenuItem = nil
        }

        let appElem = AXUIElementCreateApplication(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }

        if let item = findEditMenuItem(titled: "Paste", in: (menuBar as! AXUIElement), depth: 0) {
            cachedPasteMenuItem = (pid, item)
            var enRef: CFTypeRef?
            let enOk = (AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enRef) == .success)
                && ((enRef as? Bool) ?? true)
            if enOk {
                return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    private func findEditMenuItem(titled targetTitle: String, in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth < 6 else { return nil }

        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success,
           let title = titleRef as? String {
            if title == targetTitle {
                return element
            }
            if depth == 1 && title != "Edit" && !title.isEmpty {
                return nil
            }
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }

        for child in children {
            if let found = findEditMenuItem(titled: targetTitle, in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    // MARK: - Pasteboard-Safe Copy Probe

    private func copySelectedTextPreservingPasteboard() -> String? {
        let pb = NSPasteboard.general
        let saved = snapshotPasteboard(pb)

        // Clear pasteboard first so we can NEVER read stale clipboard contents
        pb.clearContents()
        let clearedCount = pb.changeCount

        postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

        var copied: String? = nil
        for _ in 0..<16 {
            usleep(6_000)
            if pb.changeCount != clearedCount {
                copied = pb.string(forType: .string)
                break
            }
        }

        restorePasteboard(pb, from: saved)
        return copied
    }

    public func snapshotPasteboard(_ pb: NSPasteboard = .general) -> [[(NSPasteboard.PasteboardType, Data)]] {
        guard let items = pb.pasteboardItems else { return [] }
        var snapshot: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in items {
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    pairs.append((type, data))
                }
            }
            if !pairs.isEmpty {
                snapshot.append(pairs)
            }
        }
        return snapshot
    }

    public func restorePasteboard(_ pb: NSPasteboard = .general, from snapshot: [[(NSPasteboard.PasteboardType, Data)]]) {
        pb.clearContents()
        guard !snapshot.isEmpty else { return }
        var newItems: [NSPasteboardItem] = []
        for itemPairs in snapshot {
            let item = NSPasteboardItem()
            for (type, data) in itemPairs {
                item.setData(data, forType: type)
            }
            newItems.append(item)
        }
        pb.writeObjects(newItems)
    }

    // MARK: - Key Event Synthesis

    public func postKeyStroke(keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let keyDown = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    // MARK: - Direct AX Spell Scan Fallback

    /// Directly scans the text of the focused AX text element for misspellings using `NSSpellChecker`
    /// and selects the misspelled range via `kAXSelectedTextRangeAttribute`.
    /// Used for accessory/status-bar apps (like JrnlBar) that lack a standard "Check Document Now" menu item.
    public func scanAndSelectNextMisspelledViaAX(in pid: pid_t, fromCurrentCaret: Bool = true) -> String? {
        let appElem = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let elem = focused as! AXUIElement

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valueRef) == .success,
              let fullText = valueRef as? String,
              !fullText.isEmpty else {
            return nil
        }

        let nsText = fullText as NSString
        var searchStart = 0

        if fromCurrentCaret {
            var rangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
               let rangeVal = rangeRef,
               CFGetTypeID(rangeVal) == AXValueGetTypeID() {
                var cfRange = CFRange()
                if AXValueGetValue(rangeVal as! AXValue, .cfRange, &cfRange) {
                    searchStart = cfRange.location + cfRange.length
                }
            }
        }

        if searchStart > nsText.length {
            searchStart = 0
        }

        let checker = NSSpellChecker.shared
        let language = checker.language()

        // 1. Scan forward from searchStart
        var miss = checker.checkSpelling(
            of: fullText,
            startingAt: searchStart,
            language: language,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )

        // 2. Wrap around to start if not found forward and we started mid-document
        if miss.location == NSNotFound && searchStart > 0 {
            let wrapMiss = checker.checkSpelling(
                of: fullText,
                startingAt: 0,
                language: language,
                wrap: false,
                inSpellDocumentWithTag: 0,
                wordCount: nil
            )
            if wrapMiss.location != NSNotFound && wrapMiss.location < searchStart {
                miss = wrapMiss
            }
        }

        guard miss.location != NSNotFound, miss.length > 0,
              miss.location + miss.length <= nsText.length else {
            return nil
        }

        // Programmatically select the misspelled range in the target app
        var targetRange = CFRange(location: miss.location, length: miss.length)
        if let axVal = AXValueCreate(.cfRange, &targetRange) {
            AXUIElementSetAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, axVal)
            usleep(20_000)
        }

        if let (axText, axRect) = readSelectionAndBoundsViaAX(in: pid),
           !axText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let r = axRect {
                lastKnownWordQuartzRect = r
            }
            return axText
        }

        let extracted = nsText.substring(with: miss)
        return extracted
    }
}
