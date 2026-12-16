# SpellBar User Guide

**SpellBar** is a lightweight macOS menu-bar utility that brings zero-mouse, keyboard-first spellchecking, grammar correction, and typo replacement to Chrome, Electron apps, and native macOS text fields—without losing your cursor position.

---

## Table of Contents

1. [Getting Started & Permissions](#1-getting-started--permissions)
2. [How SpellBar Works](#2-how-spellbar-works)
3. [Complete Keyboard Reference](#3-complete-keyboard-reference)
4. [Review Modes & Pill States](#4-review-modes--pill-states)
5. [Caret Restoration & Modal Safety](#5-caret-restoration--modal-safety)
6. [Contextual Grammar & Split-Compound Suggestions](#6-contextual-grammar--split-compound-suggestions)
7. [Per-App Session Ignore vs. Permanent Learn](#7-per-app-session-ignore-vs-permanent-learn)
8. [Batch Auto-Fix (`⌘⇧;`)](#8-batch-auto-fix-)
9. [Gmail & Browser Configuration](#9-gmail--browser-configuration)
10. [In-App Help & Menu Bar Controls](#10-in-app-help--menu-bar-controls)
11. [Architecture & Troubleshooting](#11-architecture--troubleshooting)

---

## 1. Getting Started & Permissions

### Installing & Launching
```bash
cd ~/workspace/swift/spellbar-mac
make test
make deploy
```
`make deploy` builds the release binary, generates the app icon, signs `SpellBar.app`, installs it to `/Applications/SpellBar.app`, and launches it in the menu bar (`Abc` with dotted underline).

To start SpellBar automatically at login, click the menu bar icon and toggle **Launch at Login** (manages `~/Library/LaunchAgents/com.msjurset.SpellBar.plist`).

### Accessibility Permission
On first launch, macOS prompts for **Accessibility** trust (`System Settings → Privacy & Security → Accessibility`). SpellBar uses Accessibility strictly on demand (`AXManualAccessibility`) to:
- Read the highlighted misspelled word and its exact screen coordinates so the pill floats directly below the word.
- Snapshot and restore your original cursor position after fixing or dismissing.
- Replace text directly via `kAXSelectedTextAttribute` in native AppKit apps (falling back to transient clipboard paste in Chromium/Electron).

> SpellBar **never** enables `AXEnhancedUserInterface`, avoiding the screen-reader DOM synchronization lag that slows down Chrome and Gmail.

---

## 2. How SpellBar Works

1. While you type, SpellBar sleeps at `0.0%` CPU using passive Carbon global hotkeys (`⌘;` and `⌘⇧;`)—no background keystroke logging.
2. When you press **`⌘;`**, SpellBar:
   - Snapshots your current caret position (`kAXSelectedTextRangeAttribute`, with an `AXSelectedTextMarkerRange` fallback for web `contenteditable` fields).
   - Triggers macOS's native **Check Document Now** (`⌘;`)—or falls back to an `NSSpellChecker` AX scan in menu-bar-less apps like JrnlBar—to highlight the nearest misspelled word or grammar issue.
   - Ranks suggestions using curated common transpositions + `NSSpellChecker` autocorrection + Damerau-Levenshtein transposition ranking.
   - Floats a dark pill directly under the highlighted word with suggestion #1 pre-selected.

---

## 3. Complete Keyboard Reference

| Shortcut | Action | Description |
| :--- | :--- | :--- |
| **`⌘;`** *(1st press)* | **Inspect & Suggest** | Highlights the nearest misspelling or grammar issue and opens the floating pill. |
| **`⌘;`** *(2nd press)* or **`⏎`** | **Fix & Return** | Replaces the word with the highlighted suggestion and **restores your cursor** to where you were typing. |
| **`⇧⏎`** | **Fix & Advance** | Replaces the word, adjusts your saved cursor offset, and immediately jumps to the next misspelling. |
| **`e`** | **Custom Edit** | Opens an inline `NoAutoFillTextField` inside the pill to type any replacement (`⏎` fix & return, `⇧⏎` fix & advance, `Esc` cancel). |
| **`i`** | **Ignore (Session)** | Ignores the word for the active app for 12 hours and jumps to the next misspelling. |
| **`a`** | **Learn Word** | Permanently adds the word to `~/Library/Spelling/LocalDictionary` and jumps to the next misspelling. |
| **`h` / `l`** or **`j` / `k`** | **Vim Home-Row Cycle** | Cycles highlight across suggestions—or across `Edit`, `Ignore`, `Learn`, and `Next` when no suggestions exist. |
| **`Tab`** / **`⇧Tab`** / **`←→`** | **Cycle Options** | Steps forward or backward through suggestions or no-suggestion action pills. |
| **`1` – `5`** | **Direct Pick** | Immediately commits suggestion `#1` through `#5`. |
| **`n`** or **`⌘'`** | **Next Error** | Skips the current word and jumps to the next red-squiggly word. |
| **`Esc`** | **Dismiss** | Closes SpellBar and **restores your cursor** to its pre-activation position. |
| **`⌘⇧;`** | **Batch Auto-Fix** | Auto-fixes up to 25 unambiguous high-confidence typos across the active field and displays a summary toast. |

---

## 4. Review Modes & Pill States

- **Suggestions Pill (`.suggestions`)**: Shows `typo → preview` in the header, compact shortcut hints (`⏎ Fix`, `⇧⏎ Fix+Next`, `e Edit`, `i Ignore`, `a Learn`, `n Next`, `Esc Dismiss`), and up to 5 numbered suggestion capsules.
- **No-Suggestions Pill (`.cleanWord(..., isMisspelled: true)`)**: When SpellBar lands on gibberish (`kjhasdkhj`) or specialized jargon (`OpenWrt`) with zero dictionary guesses, it displays an amber `!` indicator and stays open (no auto-dismiss) with 4 keyboard-navigable action pills: **`Edit (e)` → `Ignore (i)` → `Learn (a)` → `Next (n)`**. Use `Tab`/`←→`/`h`/`l` + `⏎` or press the single-letter hotkey directly.
- **Inline Edit Pill (`.editing`)**: Activated by pressing `e`. Unregisters single-letter modal hotkeys so you can type freely (including words starting with `i`, `a`, `n`, `e`, `h/j/k/l`). Uses a 5-layer autofill-suppressed `NoAutoFillTextField` so macOS never flashes phantom autocomplete popups.
- **Clean Document Pill (`.cleanWord("", isMisspelled: false)`)**: Shows a green checkmark and auto-dismisses after 3 seconds.
- **Batch Summary Toast (`.batchResult`)**: Displays corrected `from → to` chips, skipped count, and a `⌘Z Undo` hint. Typing immediately dismisses the toast and resumes normal input.

---

## 5. Caret Restoration & Modal Safety

- **Length-Adjusted Caret Math**: If your cursor was at the end of a paragraph and you fix an earlier typo (`speling` → `spelling`, `+1` UTF-16 code unit), SpellBar shifts your saved caret by `+1` so it lands at the exact same spot after the last character you typed. Chained `⇧⏎` fixes accumulate every delta cleanly.
- **Esc Restores Too**: Dismissing with `Esc` restores your original caret instead of leaving it stranded at the highlighted word.
- **Modal Key-Swallow Guard**: While `.suggestions` or `.cleanWord` is open, a temporary session `CGEventTap` swallows stray printable keys so accidental keystrokes never overwrite the highlighted word in the underlying app. Modifier shortcuts (`⌘`, `⌃`, `⌥`) and modal navigation keys pass through untouched.

---

## 6. Contextual Grammar & Split-Compound Suggestions

When macOS flags a multi-word grammar issue (blue dotted underline, such as `"some thing"`):
1. `AccessibilityBridge.readSelectionContext` extracts a bounded paragraph window (±300 UTF-16 code units) and the selection's local `NSRange`.
2. When no individual token is misspelled, `SpellEngine.analyze` runs `NSSpellChecker.shared.check(..., types: .grammar)` on that window and extracts matching `NSGrammarCorrections` (e.g. `"some thing"` → `"something"`).
3. If AX context is unavailable (e.g. restricted webviews), a two-word split-compound fallback checks whether joining the two words forms a valid dictionary word.
4. Multi-word clean selections with no spelling or grammar issue return empty suggestions instead of bogus last-word neighbor edits.

---

## 7. Per-App Session Ignore vs. Permanent Learn

- **Ignore (`i`)**: Stored in memory per target app bundle ID (`com.google.Chrome`, `com.apple.Notes`, etc.) with a **12-hour TTL**.
  - Ignoring a project codename in Chrome does not hide it in Notes.
  - Briefly `⌘Tab`-ing to another app to copy a link and returning to Chrome preserves your ignore.
  - Clear all session ignores early anytime via the menu bar item **Clear Session Ignored Words (N)**.
- **Learn (`a`)**: Calls `NSSpellChecker.shared.learnWord(_:)`, persisting permanently to `~/Library/Spelling/LocalDictionary` (honored by native macOS apps and Chrome) and immediately adding the word to the current app's skip list.

---

## 8. Batch Auto-Fix (`⌘⇧;`)

Press **`⌘⇧;`** to sweep the active text field and auto-fix up to 25 safe, unambiguous typos in one pass:
- **Auto-fixes**: Curated common typos (`teh`, `definately`, `seperate`, `speling`, etc.), pure letter transpositions, and single-word `NSSpellChecker` top guesses within tight Damerau-Levenshtein distance thresholds.
- **Safely skips**: Short words (`< 3` chars), ALL-CAPS acronyms (`API`, `JSON`), camelCase/PascalCase identifiers (`myVar`, `iPhone`), CLI flags/paths (`--verbose`, `foo_bar`), multi-word grammar phrases, and any session-ignored words.

---

## 9. Gmail & Browser Configuration

Gmail's built-in JavaScript spellchecker can compete with macOS `⌘;`. For the cleanest setup:
1. Open Gmail **Settings ⚙️ → See all settings → General**.
2. Set **Spelling** to **Spelling suggestions off**.
3. Keep **Smart Compose** (`Writing suggestions on`) and **Grammar** enabled.
4. Click **Save Changes**.

---

## 10. In-App Help & Menu Bar Controls

Click the **SpellBar** menu bar icon (`Abc`) to access:
- **Accessibility Permission** status and quick link to System Settings.
- **Check & Fix Misspelled Word (`⌘;`)** and **Batch Auto-Fix All Typos (`⌘⇧;`)**.
- **Clear Session Ignored Words (N)** (shown whenever session ignores are active).
- **Launch at Login** toggle.
- **SpellBar Help… (`⌘?`)** — opens the offline in-app reference window.

---

## 11. Architecture & Troubleshooting

- **Clipboard Safety**: Clipboard-based replacements in Chromium/Electron mark transient pasteboard types (`org.nspasteboard.TransientType`, `AutoGeneratedType`, `ConcealedType`) so clipboard managers (Raycast, Alfred, Maccy, Paste, 1Password) ignore them, and restore your original clipboard automatically.
- **Debug Logs**: Diagnostic traces are written to `/tmp/spellbar-debug.log` when troubleshooting Accessibility behavior in a specific app.
- **Unit Tests**: Run `make test` (`swift test`) to verify all 17 tests covering typo ranking, grammar context, split-compound fallback, caret math, per-app ignore TTL, and transient pasteboard metadata.
