import Foundation

/// Pure, testable helper functions governing fast-path skipping, token/time budgets,
/// coding homophone cleanup, wrapper stripping, and anti-hallucination validation for
/// on-device LLM dictation formatting.
public enum SmartFormattingGuardrails {
    /// Returns `true` when the transcript is short and already clean (e.g. "Yes.", "How are you?",
    /// "Sounds good.") with no emoji, list, command, email, or coding-homophone cues, so we can
    /// skip the LLM in 0 ms and avoid unnecessary model latency or hallucination risk.
    public static func shouldSkipLLM(for text: String, context: FormattingContext = .general) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Never skip if the user spoke an emoji cue, layout command, list cue, or self-correction.
        if EmojiProcessor.containsEmojiCue(trimmed) {
            return false
        }

        let lower = trimmed.lowercased()
        if lower.contains("bullet") || lower.contains("new line") || lower.contains("new paragraph") {
            return false
        }

        // Never skip short coding commands like "get pull" or "get pulled" in code editors/terminals.
        if context == .code && (lower.contains("get ") || lower.contains("git ")) {
            return false
        }
        if containsUnambiguousGitHomophone(lower) {
            return false
        }

        let containsCJK = trimmed.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) ||
            (0x4E00...0x9FFF).contains(scalar.value) ||
            (0xAC00...0xD7AF).contains(scalar.value)
        }
        if containsCJK {
            return trimmed.count <= 4
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if words.count <= 2 && trimmed.count <= 24 {
            return true
        }

        // Also skip already-punctuated, properly capitalized 3–5 word utterances like
        // "How are you?", "What is it?", "Sounds good to me." — Cohere Transcribe already
        // punctuated them cleanly, and sending tiny clean sentences to a 3B LLM only risks
        // over-editing or prompt echoing.
        if words.count <= 5 && trimmed.count <= 36 && !trimmed.contains("\n") {
            let startsCapitalized = trimmed.first?.isUppercase == true
            let endsWithPunctuation = trimmed.last.map { ".!?".contains($0) } == true
            if startsCapitalized && endsWithPunctuation {
                return true
            }
        }

        return false
    }

    /// Fixes unambiguous developer speech-to-text homophones (such as "get pull" -> "git pull",
    /// "get commit" -> "git commit", "get hub" -> "GitHub") deterministically in 0 ms without
    /// touching ordinary English phrases like "get pulled into a meeting".
    public static func fixUnambiguousCodingHomophones(in text: String) -> String {
        guard !text.isEmpty else { return text }
        let lower = text.lowercased()
        guard lower.contains("get ") || lower.contains("get-") else { return text }

        var result = text
        for (pattern, replacement) in unambiguousCodingRegexes {
            let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
            result = pattern.stringByReplacingMatches(
                in: result,
                options: [],
                range: nsRange,
                withTemplate: replacement
            )
        }
        return result
    }

    /// Tight upper bound on generated tokens so the on-device model can never ramble or hang,
    /// while leaving ample headroom for re-emitting the transcript + bullet/email formatting + CJK.
    public static func maximumResponseTokens(for text: String) -> Int {
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        let charCount = text.count
        let estimatedInputTokens = max(Int(Double(wordCount) * 1.4), charCount / 3)
        let budget = Int(Double(estimatedInputTokens) * 1.8) + 48
        return min(max(budget, 64), 1024)
    }

    /// Dynamic timeout scaled to input length so short dictations never stall while long
    /// paragraphs still get enough time to finish formatting on the Neural Engine.
    public static func timeoutSeconds(for text: String) -> Double {
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        return min(6.5, max(2.8, 2.0 + Double(wordCount) * 0.025))
    }

    /// Removes occasional wrapper tags (`<transcript>...</transcript>`) or outer quotes
    /// that small on-device models sometimes echo when editing.
    public static func stripWrapperArtifacts(output: String, originalInput: String) -> String {
        var cleaned = output.trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.hasPrefix("<transcript>") {
            cleaned.removeFirst("<transcript>".count)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.hasSuffix("</transcript>") {
            cleaned.removeLast("</transcript>".count)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if cleaned.hasPrefix("```"), cleaned.hasSuffix("```"), !originalInput.contains("```") {
            let lines = cleaned.components(separatedBy: "\n")
            if lines.count >= 3 {
                cleaned = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let inputTrimmed = originalInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotePairs: [(Character, Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}")]
        for (open, close) in quotePairs {
            if cleaned.count >= 2,
               cleaned.first == open, cleaned.last == close,
               !(inputTrimmed.first == open && inputTrimmed.last == close) {
                cleaned = String(cleaned.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return cleaned
    }

    /// Validates that `output` is a faithful edit of `input` — rejecting empty output,
    /// assistant meta-chatter/refusals, prompt regurgitation/hallucinations, runaway
    /// question-answering, and truncated tails.
    public static func isPlausibleEdit(input: String, output: String) -> Bool {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty, !trimmedOutput.isEmpty else { return false }

        // 1. Reject obvious assistant chatter or safety refusal prefixes unless present in input.
        let lowerInput = trimmedInput.lowercased()
        let lowerOutput = trimmedOutput.lowercased()
        for prefix in disallowedAssistantPrefixes {
            if lowerOutput.hasPrefix(prefix) && !lowerInput.hasPrefix(prefix) {
                return false
            }
        }

        // 2. Reject runaway expansions (signature of answering a question or hallucinating extra sentences).
        let maxChars = Int(Double(trimmedInput.count) * 1.55) + 28
        if trimmedOutput.count > maxChars {
            return false
        }

        // 3. Reject severe truncation on medium/long transcripts (e.g. token-cap cutoff).
        let inputWordTokens = normalizedWordTokens(in: trimmedInput)
        let outputWordTokens = normalizedWordTokens(in: trimmedOutput)
        if inputWordTokens.count >= 10 {
            let minExpectedWords = max(3, Int(Double(inputWordTokens.count) * 0.45))
            if outputWordTokens.count < minExpectedWords {
                return false
            }
        }

        // 4. Word-faithfulness check: ensure the output actually comes from the speaker's words
        //    rather than regurgitated prompt text or unrelated hallucinations.
        if inputWordTokens.count >= 2 && outputWordTokens.count >= 3 {
            let inputSet = Set(inputWordTokens)
            var matchedCount = 0
            for word in outputWordTokens {
                if inputSet.contains(word) || hasCloseStemMatch(word, in: inputSet) {
                    matchedCount += 1
                }
            }
            let overlapRatio = Double(matchedCount) / Double(outputWordTokens.count)
            if overlapRatio < 0.50 {
                return false
            }
        }

        return true
    }

    // MARK: - Private Helpers

    private static func normalizedWordTokens(in text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func hasCloseStemMatch(_ word: String, in inputSet: Set<String>) -> Bool {
        // Allow common spoken/written equivalences (contractions, numbers, git/get, etc.).
        if word == "git" && inputSet.contains("get") { return true }
        if word == "github" && (inputSet.contains("get") || inputSet.contains("hub")) { return true }
        if word == "json" && inputSet.contains("jay") { return true }
        if word == "sql" && inputSet.contains("sequel") { return true }
        if word.allSatisfy(\.isNumber) { return true }
        guard word.count >= 3 else { return false }
        let prefix = String(word.prefix(3))
        return inputSet.contains { candidate in
            candidate.count >= 3 && candidate.hasPrefix(prefix)
        }
    }

    private static func containsUnambiguousGitHomophone(_ lower: String) -> Bool {
        guard lower.contains("get ") || lower.contains("get-") else { return false }
        for cue in gitHomophoneCues where lower.contains(cue) {
            return true
        }
        return false
    }

    private static let gitHomophoneCues: [String] = [
        "get pull", "get push", "get commit", "get rebase", "get checkout", "get stash",
        "get diff", "get merge", "get clone", "get fetch", "get status", "get branch",
        "get reset", "get init", "get cherry", "get hub", "get lab", "get ignore",
        "get-pull", "get-push", "get-commit", "get-hub", "get-lab",
    ]

    private static let unambiguousCodingRegexes: [(NSRegularExpression, String)] = {
        let pairs: [(String, String)] = [
            (#"\b[Gg]et[\s-]+pull\b"#, "git pull"),
            (#"\b[Gg]et[\s-]+push\b"#, "git push"),
            (#"\b[Gg]et[\s-]+commit\b"#, "git commit"),
            (#"\b[Gg]et[\s-]+rebase\b"#, "git rebase"),
            (#"\b[Gg]et[\s-]+checkout\b"#, "git checkout"),
            (#"\b[Gg]et[\s-]+stash\b"#, "git stash"),
            (#"\b[Gg]et[\s-]+diff\b"#, "git diff"),
            (#"\b[Gg]et[\s-]+merge\b"#, "git merge"),
            (#"\b[Gg]et[\s-]+clone\b"#, "git clone"),
            (#"\b[Gg]et[\s-]+fetch\b"#, "git fetch"),
            (#"\b[Gg]et[\s-]+status\b"#, "git status"),
            (#"\b[Gg]et[\s-]+branch\b"#, "git branch"),
            (#"\b[Gg]et[\s-]+reset\b"#, "git reset"),
            (#"\b[Gg]et[\s-]+init\b"#, "git init"),
            (#"\b[Gg]et[\s-]+cherry[\s-]+pick\b"#, "git cherry-pick"),
            (#"\b[Gg]et[\s-]+hub\b"#, "GitHub"),
            (#"\b[Gg]et[\s-]+lab\b"#, "GitLab"),
            (#"\b[Gg]et[\s-]+ignore\b"#, ".gitignore"),
        ]
        return pairs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                return nil
            }
            return (regex, replacement)
        }
    }()

    private static let disallowedAssistantPrefixes: [String] = [
        "sure, here",
        "sure! here",
        "here is the ",
        "here's the ",
        "formatted transcript:",
        "edited transcript:",
        "corrected transcript:",
        "i cannot ",
        "i can't ",
        "i'm sorry, i can't",
        "i'm sorry, but i can't",
        "as an ai",
    ]
}
