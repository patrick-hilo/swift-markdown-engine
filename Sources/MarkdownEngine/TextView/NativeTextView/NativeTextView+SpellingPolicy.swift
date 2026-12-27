//
//  NativeTextView+SpellingPolicy.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Spell-check suppression inside code spans, code blocks, LaTeX, and other
//  coordinator-flagged tokens — anything that should be exempt from the
//  default underline pass.
//

import AppKit

extension NativeTextView {
    override func setSpellingState(_ value: Int, range charRange: NSRange) {
        PerfTrace.accumulate("spellCb") { applySpellingPolicy(value, range: charRange) }
    }

    private func applySpellingPolicy(_ value: Int, range charRange: NSRange) {
        // AppKit can deliver pending spell results to a closed editor after
        // releasing the delegate. Its fallback would reparse the old document
        // on the main thread while the new document is being opened.
        guard !editorWasDismantled else { return }
        if value != 0 {
            let text = string
            if let coordinator = delegate as? NativeTextViewCoordinator {
                // Use the same parsed ranges as editing. Scanning the whole
                // document for delimiters here used to cost two passes per mark.
                if coordinator.isInsideSpellcheckSuppressedToken(range: charRange, in: text) {
                    return
                }
            } else {
                let registry = configuration.extensionRegistry
                if text.contains("`") && MarkdownDetection.isInsideCodeBlock(range: charRange, in: text, registry: registry) {
                    return
                }
                if text.contains("$") && MarkdownDetection.isInsideLatex(location: charRange.location, in: text, registry: registry) {
                    return
                }
            }
        }
        super.setSpellingState(value, range: charRange)
    }
}
