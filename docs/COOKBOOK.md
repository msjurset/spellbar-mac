# SpellBar Cookbook

Practical, end-to-end recipes for common macOS writing and editing workflows with **SpellBar**.

---

## Recipe 1: In-Flow Spot Fix Without Losing Your Place

**Scenario:** You are typing a long paragraph in Chrome or Notes and notice a typo (`definately`) two sentences back, while your cursor is at the very end of the paragraph.

**Steps:**
1. Keep your cursor right where you are typing and press **`⌘;`**.
2. SpellBar highlights `definately`, floats the suggestion pill beneath it with `definitely` pre-selected, and saves your original cursor position.
3. Press **`⏎`** (or tap **`⌘;`** a second time).
4. SpellBar replaces `definately` → `definitely`, dismisses the pill, and restores your cursor to the exact end of the paragraph—even if the replacement had a different character length.
5. Keep typing immediately with zero mouse movement.

**Pro-Tip:** Holding `⌘` and double-tapping `;` (`⌘;` → `;`) gives you one-handed instant correction for obvious #1 suggestions.

---

## Recipe 2: Rapid Section Sweep with `⇧⏎` (Fix & Advance)

**Scenario:** You just drafted a quick 4-sentence Slack message or email with 5 different typos and want to review and fix each one in sequence without hitting `⌘;` five separate times.

**Steps:**
1. Press **`⌘;`** to highlight the first misspelling.
2. Pick the right suggestion (`1`–`5`, `Tab`, or `h`/`l`) and press **`⇧⏎`**.
3. SpellBar fixes the word, adjusts your saved original cursor offset for any length change, and immediately jumps to the next misspelling.
4. Repeat **`⇧⏎`** across each remaining typo (or press **`n`** to skip one).
5. On the last typo, press **`⏎`** (or let SpellBar finish when no more errors remain)—your cursor returns right back to where you started.

---

## Recipe 3: Fixing Gibberish or Custom Words with Inline Edit (`e`)

**Scenario:** You accidentally mashed the keyboard (`kjhasdkhj`) or typed an unusual term where macOS has no valid suggestions, and you want to replace it cleanly without losing your cursor.

**Steps:**
1. When SpellBar highlights `kjhasdkhj`, it displays the amber `!` no-suggestions pill with **`Edit (e)`** highlighted—and stays open without timing out.
2. Press **`e`** (or **`⏎`** since `Edit (e)` is highlighted).
3. Type your intended replacement word (e.g., `kubernetes` or `already`)—all keys including `i`, `a`, `n`, and `h/j/k/l` type normally inside the pill.
4. Press **`⏎`** to replace `kjhasdkhj` and jump your cursor back to where you were typing—or press **`⇧⏎`** to replace it and move straight to the next misspelling.

**Under the Hood:** SpellBar temporarily unregisters its modal hotkeys and focuses an autofill-suppressed `NoAutoFillTextField`, then re-activates your target app before applying the replacement and restoring your caret.

---

## Recipe 4: Handling Technical Jargon & Names (`i` vs. `a`)

**Scenario:** You're writing a status update mentioning a temporary client codename (`KestrelX`) and a permanent tool name (`OpenWrt`).

**Steps:**
1. When SpellBar lands on `KestrelX`, press **`i`** (**Ignore for Session**).
   - SpellBar skips every remaining occurrence of `KestrelX` in the current app for 12 hours—even if you `⌘Tab` away to copy a link and come back—without hiding `KestrelX` in other apps.
2. When SpellBar lands on `OpenWrt`, press **`a`** (**Learn Word**).
   - SpellBar adds `OpenWrt` permanently to `~/Library/Spelling/LocalDictionary`, so macOS apps and Chrome stop flagging it system-wide.
3. If you ever accidentally ignore a word, click the **SpellBar** menu bar icon and choose **Clear Session Ignored Words (N)**.

---

## Recipe 5: One-Shot Cleanup with Batch Auto-Fix (`⌘⇧;`)

**Scenario:** You just wrote a long technical PR description or email containing a mix of obvious typos (`teh`, `seperate`, `recieve`) and code identifiers (`myVar`, `--verbose`, `API`).

**Steps:**
1. Press **`⌘⇧;`**.
2. SpellBar scans the active field, auto-corrects up to 25 unambiguous typos, and safely skips `myVar`, `--verbose`, `API`, multi-word grammar phrases, and any session-ignored words.
3. A compact toast summarizes every fix (`teh → the`, `seperate → separate`) and notes how many ambiguous words were skipped.
4. If any ambiguous words remain, press **`⌘;`** to review only those manually; if you ever want to revert, press **`⌘Z`** in the target app.

---

## Recipe 6: Fixing Blue-Underline Grammar Issues (`some thing` → `something`)

**Scenario:** macOS flags `"some thing"` with a blue dotted grammar underline in Notes, Mail, or Chrome.

**Steps:**
1. Press **`⌘;`** to select `"some thing"`.
2. SpellBar reads a ±300-character paragraph window around the selection, queries `NSSpellChecker` grammar corrections (falling back to split-compound validation if AX context is restricted), and offers **`something`** as suggestion #1.
3. Press **`⏎`** to replace `"some thing"` with `"something"` and return your cursor to its original spot.
