import XCTest
@testable import SpellBarLib

final class SpellBarTests: XCTestCase {
    func testSplitTriviaPreservesLeadingAndTrailingSpaces() {
        let engine = SpellEngine.shared
        let res = engine.splitTrivia("  recieve, ")
        XCTAssertEqual(res.leading, "  ")
        XCTAssertEqual(res.core, "recieve")
        XCTAssertEqual(res.trailing, ", ")
    }

    @MainActor
    func testAnalyzeCommonTyposAndCasing() {
        let engine = SpellEngine.shared

        let lower = engine.analyze("teh")
        XCTAssertTrue(lower.isMisspelled)
        XCTAssertEqual(lower.suggestions.first, "the")

        let title = engine.analyze("Teh ")
        XCTAssertEqual(title.suggestions.first, "The")
        XCTAssertEqual(title.formattedReplacement(using: title.suggestions[0]), "The ")

        let upper = engine.analyze("DEFINATELY")
        XCTAssertEqual(upper.suggestions.first, "DEFINITELY")
    }

    func testEditDistanceAndTranspositionRanking() {
        let engine = SpellEngine.shared
        // "hte" is 1 transposition away from "the"
        XCTAssertEqual(engine.editDistance("hte", "the"), 1)

        let ranked = engine.rankGuesses(["hat", "the", "heated"], original: "hte")
        XCTAssertEqual(ranked.first, "the")
    }

    @MainActor
    func testSpellBarStateCycling() {
        let state = SpellBarState()
        let analysis = WordAnalysis(
            originalRaw: "definately",
            leadingTrivia: "",
            coreWord: "definately",
            trailingTrivia: "",
            isMisspelled: true,
            suggestions: ["definitely", "defiantly", "definite"]
        )
        state.mode = .suggestions(analysis)
        XCTAssertEqual(state.activeIndex, 0)

        state.advanceHighlight(forward: true)
        XCTAssertEqual(state.activeIndex, 1)

        state.advanceHighlight(forward: true)
        XCTAssertEqual(state.activeIndex, 2)

        state.advanceHighlight(forward: true)
        XCTAssertEqual(state.activeIndex, 0)

        state.advanceHighlight(forward: false)
        XCTAssertEqual(state.activeIndex, 2)
    }

    @MainActor
    func testMultiWordSelectionIsolatesMisspelledWord() {
        let engine = SpellEngine.shared
        let analysis = engine.analyze("preceding definately.")
        XCTAssertTrue(analysis.isMisspelled)
        XCTAssertEqual(analysis.leadingTrivia, "preceding ")
        XCTAssertEqual(analysis.coreWord, "definately")
        XCTAssertEqual(analysis.trailingTrivia, ".")
        XCTAssertEqual(analysis.suggestions.first, "definitely")
        XCTAssertEqual(analysis.formattedReplacement(using: "definitely"), "preceding definitely.")
    }

    @MainActor
    func testHighConfidenceSuggestionOnCommonTypos() {
        let engine = SpellEngine.shared

        let teh = engine.analyze("teh")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: teh), "the")

        let titleTeh = engine.analyze("Teh")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: titleTeh), "The")

        let def = engine.analyze("definately")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: def), "definitely")

        let sep = engine.analyze("seperate")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: sep), "separate")

        let spel = engine.analyze("speling")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: spel), "spelling")

        let dmg = engine.analyze("damged")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: dmg), "damaged")

        let pkg = engine.analyze("pakage")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: pkg), "package")
    }

    @MainActor
    func testHighConfidenceSuggestionRejectsUnsafeTokens() {
        let engine = SpellEngine.shared

        // Short words (< 3 chars)
        let shortWord = engine.analyze("am")
        XCTAssertNil(engine.highConfidenceSuggestion(for: shortWord))

        // All-caps acronyms
        let acronym = engine.analyze("API")
        XCTAssertNil(engine.highConfidenceSuggestion(for: acronym))

        // camelCase identifiers
        let camel = engine.analyze("myVar")
        XCTAssertNil(engine.highConfidenceSuggestion(for: camel))

        // Flags and symbols
        let flag = engine.analyze("--verbose")
        XCTAssertNil(engine.highConfidenceSuggestion(for: flag))
    }

    func testBatchFixSummaryModel() {
        let item1 = BatchFixSummary(from: "teh", to: "the")
        let item2 = BatchFixSummary(from: "teh", to: "the")
        let item3 = BatchFixSummary(from: "definately", to: "definitely")

        XCTAssertEqual(item1, item2)
        XCTAssertNotEqual(item1, item3)
        XCTAssertEqual(item1.from, "teh")
        XCTAssertEqual(item1.to, "the")
    }

    @MainActor
    func testAnalyzeWhilTypo() {
        let engine = SpellEngine.shared
        let analysis = engine.analyze("Whil")
        XCTAssertTrue(analysis.isMisspelled)
        XCTAssertEqual(analysis.coreWord, "Whil")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: analysis), "While")

        let phraseAnalysis = engine.analyze("Whil I have found this")
        XCTAssertTrue(phraseAnalysis.isMisspelled)
        XCTAssertEqual(phraseAnalysis.coreWord, "Whil")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: phraseAnalysis), "While")
    }

    func testTransientPasteboardConcealedMetadata() {
        let customPb = NSPasteboard.withUniqueName()
        let bridge = AccessibilityBridge.shared
        bridge.writeTransientString("replacementText", to: customPb)

        XCTAssertEqual(customPb.string(forType: .string), "replacementText")
        let types = customPb.types ?? []
        XCTAssertTrue(types.contains(AccessibilityBridge.transientPasteboardType))
        XCTAssertTrue(types.contains(AccessibilityBridge.autoGeneratedPasteboardType))
        XCTAssertTrue(types.contains(AccessibilityBridge.concealedPasteboardType))

        // Test snapshot & restore preserving types
        let snapshot = bridge.snapshotPasteboard(customPb)
        XCTAssertFalse(snapshot.isEmpty)

        customPb.clearContents()
        XCTAssertNil(customPb.string(forType: .string))

        bridge.restorePasteboard(customPb, from: snapshot)
        XCTAssertEqual(customPb.string(forType: .string), "replacementText")
        let restoredTypes = customPb.types ?? []
        XCTAssertTrue(restoredTypes.contains(AccessibilityBridge.transientPasteboardType))
        XCTAssertTrue(restoredTypes.contains(AccessibilityBridge.autoGeneratedPasteboardType))
    }

    func testAdjustedCaretRangeAfterReplacement() {
        // Caret after typo, replacement longer (+1): "I speling this|" (caret=14), "speling" at [2, 9) -> "spelling" (len 8)
        let afterLonger = AccessibilityBridge.adjustedCaretRange(
            originalCaret: CFRange(location: 14, length: 0),
            replacedRange: CFRange(location: 2, length: 7),
            replacementUTF16Length: 8,
            maxLength: 15
        )
        XCTAssertEqual(afterLonger.location, 15)
        XCTAssertEqual(afterLonger.length, 0)

        // Caret after typo, replacement shorter (-1): "I thhe cat|" (caret=10), "thhe" at [2, 6) -> "the" (len 3)
        let afterShorter = AccessibilityBridge.adjustedCaretRange(
            originalCaret: CFRange(location: 10, length: 0),
            replacedRange: CFRange(location: 2, length: 4),
            replacementUTF16Length: 3,
            maxLength: 9
        )
        XCTAssertEqual(afterShorter.location, 9)
        XCTAssertEqual(afterShorter.length, 0)

        // Caret before typo: stays at exact original index regardless of replacement length
        let beforeTypo = AccessibilityBridge.adjustedCaretRange(
            originalCaret: CFRange(location: 3, length: 0),
            replacedRange: CFRange(location: 10, length: 7),
            replacementUTF16Length: 12,
            maxLength: 40
        )
        XCTAssertEqual(beforeTypo.location, 3)
        XCTAssertEqual(beforeTypo.length, 0)

        // Caret strictly inside typo: lands right after the fixed word
        let insideTypo = AccessibilityBridge.adjustedCaretRange(
            originalCaret: CFRange(location: 5, length: 0),
            replacedRange: CFRange(location: 2, length: 7),
            replacementUTF16Length: 8,
            maxLength: 20
        )
        XCTAssertEqual(insideTypo.location, 10)
        XCTAssertEqual(insideTypo.length, 0)

        // Clamps safely to maxLength
        let clamped = AccessibilityBridge.adjustedCaretRange(
            originalCaret: CFRange(location: 50, length: 0),
            replacedRange: CFRange(location: 0, length: 3),
            replacementUTF16Length: 5,
            maxLength: 40
        )
        XCTAssertEqual(clamped.location, 40)
    }

    @MainActor
    func testSessionIgnoreBlocksHighConfidenceAutoFix() {
        let engine = SpellEngine.shared
        defer { engine.clearSessionIgnoredWords() }

        let before = engine.analyze("definately")
        XCTAssertEqual(engine.highConfidenceSuggestion(for: before), "definitely")

        engine.ignoreForSession("Definately")
        XCTAssertTrue(engine.isIgnoredInSession("definately"))
        XCTAssertTrue(engine.isIgnoredInSession("DEFINATELY"))
        XCTAssertNil(engine.highConfidenceSuggestion(for: before))

        engine.clearSessionIgnoredWords()
        XCTAssertFalse(engine.isIgnoredInSession("definately"))
        XCTAssertEqual(engine.highConfidenceSuggestion(for: before), "definitely")
    }

    @MainActor
    func testPerAppScopedIgnoreAndExpirationTTL() {
        let engine = SpellEngine.shared
        defer { engine.clearSessionIgnoredWords() }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let analysis = engine.analyze("definately")

        engine.ignoreForSession("definately", appScope: "com.google.Chrome", now: t0)

        // Ignored in Chrome, NOT in Notes
        XCTAssertTrue(engine.isIgnoredInSession("definately", appScope: "com.google.Chrome", now: t0.addingTimeInterval(60)))
        XCTAssertFalse(engine.isIgnoredInSession("definately", appScope: "com.apple.Notes", now: t0.addingTimeInterval(60)))
        XCTAssertNil(engine.highConfidenceSuggestion(for: analysis, appScope: "com.google.Chrome", now: t0.addingTimeInterval(60)))
        XCTAssertEqual(engine.highConfidenceSuggestion(for: analysis, appScope: "com.apple.Notes", now: t0.addingTimeInterval(60)), "definitely")

        // Still active at 11h59m
        let beforeExpiry = t0.addingTimeInterval(SpellEngine.defaultIgnoreTTL - 60)
        XCTAssertTrue(engine.isIgnoredInSession("definately", appScope: "com.google.Chrome", now: beforeExpiry))

        // Automatically expires after 12h
        let afterExpiry = t0.addingTimeInterval(SpellEngine.defaultIgnoreTTL + 1)
        XCTAssertFalse(engine.isIgnoredInSession("definately", appScope: "com.google.Chrome", now: afterExpiry))
        XCTAssertEqual(engine.highConfidenceSuggestion(for: analysis, appScope: "com.google.Chrome", now: afterExpiry), "definitely")
    }

    @MainActor
    func testSpellBarStateShiftEnterIgnoreAndLearnCallbacks() {
        let state = SpellBarState()
        let analysis = WordAnalysis(
            originalRaw: "speling",
            leadingTrivia: "",
            coreWord: "speling",
            trailingTrivia: "",
            isMisspelled: true,
            suggestions: ["spelling", "spewing"]
        )
        state.mode = .suggestions(analysis)

        var committedAdvance: String?
        var ignoredWord: String?
        var learnedWord: String?

        state.onCommitAndAdvance = { committedAdvance = $0 }
        state.onIgnoreWord = { ignoredWord = $0 }
        state.onLearnWord = { learnedWord = $0 }

        state.commitActiveAndAdvance()
        XCTAssertEqual(committedAdvance, "spelling")

        state.ignoreCurrent()
        XCTAssertEqual(ignoredWord, "speling")

        state.learnCurrent()
        XCTAssertEqual(learnedWord, "speling")

        // Also works in cleanWord mode (e.g. jargon with no suggestions)
        ignoredWord = nil
        learnedWord = nil
        var editStartedWord: String?
        state.onStartEdit = { editStartedWord = $0 }
        state.mode = .cleanWord("OpenWrt", isMisspelled: true)
        state.ignoreCurrent()
        state.learnCurrent()
        state.startEditCurrent()
        XCTAssertEqual(ignoredWord, "OpenWrt")
        XCTAssertEqual(learnedWord, "OpenWrt")
        XCTAssertEqual(editStartedWord, "OpenWrt")

        // Verify Tab / arrow cycling + Return across [Edit, Ignore, Learn, Next] when no suggestions exist
        var triggered: [String] = []
        state.onStartEdit = { _ in triggered.append("edit") }
        state.onIgnoreWord = { _ in triggered.append("ignore") }
        state.onLearnWord = { _ in triggered.append("learn") }
        state.onNextMisspelled = { triggered.append("next") }

        state.activeIndex = 0
        state.mode = .cleanWord("kjhasdkhj", isMisspelled: true)
        state.commitActive()                  // 0 -> edit
        state.advanceHighlight(forward: true) // 1 -> ignore
        state.commitActive()
        state.advanceHighlight(forward: true) // 2 -> learn
        state.commitActive()
        state.advanceHighlight(forward: true) // 3 -> next
        state.commitActive()
        state.advanceHighlight(forward: true) // wraps back to 0 -> edit
        XCTAssertEqual(state.activeIndex, 0)
        XCTAssertEqual(triggered, ["edit", "ignore", "learn", "next"])
    }

    @MainActor
    func testGrammarSelectionWithContextSuggestsSomething() {
        let engine = SpellEngine.shared
        let sentence = "I don't think finding a job in this market is some thing anyone enjoys."
        let range = (sentence as NSString).range(of: "some thing")

        let analysis = engine.analyze("some thing", context: sentence, selectedRangeInContext: range)
        XCTAssertTrue(analysis.isMisspelled)
        XCTAssertEqual(analysis.coreWord, "some thing")
        XCTAssertEqual(analysis.suggestions.first, "something")
        XCTAssertEqual(analysis.formattedReplacement(using: "something"), "something")
        // Multi-word grammar phrases should stay interactive (not auto-applied in unattended batch mode)
        XCTAssertNil(engine.highConfidenceSuggestion(for: analysis))
    }

    @MainActor
    func testSplitCompoundFallbackWithoutContext() {
        let engine = SpellEngine.shared

        let lower = engine.analyze("some thing")
        XCTAssertTrue(lower.isMisspelled)
        XCTAssertEqual(lower.coreWord, "some thing")
        XCTAssertEqual(lower.suggestions, ["something"])

        let title = engine.analyze("Some thing ")
        XCTAssertTrue(title.isMisspelled)
        XCTAssertEqual(title.coreWord, "Some thing")
        XCTAssertEqual(title.suggestions, ["Something"])
        XCTAssertEqual(title.formattedReplacement(using: "Something"), "Something ")
    }

    @MainActor
    func testCleanMultiWordSelectionDoesNotSuggestLastWordNeighbors() {
        let engine = SpellEngine.shared
        let analysis = engine.analyze("hello world")
        XCTAssertFalse(analysis.isMisspelled)
        XCTAssertEqual(analysis.coreWord, "hello world")
        XCTAssertTrue(analysis.suggestions.isEmpty)
    }
}

