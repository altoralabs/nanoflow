import Foundation

/// Pure, testable helper functions governing fast-path skipping, token/time budgets,
/// wrapper cleanup, and anti-hallucination validation for on-device LLM dictation formatting.
public enum SmartFormattingGuardrails {
    /// Returns `true` when the transcript is trivially short (e.g. "Yes.", "Okay", "Sounds good.")
    /// and contains no emoji, list, command, or coding-homophone cues, so we can skip the LLM in 0 ms.
    public static func shouldSkipLLM(for text: String, context: FormattingContext = .general) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Never skip if the user spoke an emoji cue or formatting cue.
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

        // Skip tiny 1–2 word utterances (like "Yes.", "Thanks!", "Altora.") unless they have
        // non-ASCII scripts where word count is not space-delimited (e.g. CJK).
        let containsCJK = trimmed.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) ||
            (0x4E00...0x9FFF).contains(scalar.value) ||
            (0xAC00...0xD7AF).contains(scalar.value)
        }
        if containsCJK {
            return trimmed.count <= 4
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.count <= 2 && trimmed.count <= 24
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

        // Strip echoed <transcript>...</transcript> tags if present.
        if cleaned.hasPrefix("<transcript>") {
            cleaned.removeFirst("<transcript>".count)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.hasSuffix("</transcript>") {
            cleaned.removeLast("</transcript>".count)
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Strip accidental markdown code fences if the input didn't have them.
        if cleaned.hasPrefix("```"), cleaned.hasSuffix("```"), !originalInput.contains("```") {
            let lines = cleaned.components(separatedBy: "\n")
            if lines.count >= 3 {
                cleaned = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip surrounding quotes only if the original input was NOT quoted.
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

    /// Validates that `output` is a plausible edit of `input` — rejecting empty output,
    /// assistant meta-chatter/refusals, runaway question-answering, and truncated tails.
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

        // 2. Reject runaway expansions (signature of answering a question instead of editing it).
        let maxChars = max(Int(Double(trimmedInput.count) * 1.65) + 48, 100)
        if trimmedOutput.count > maxChars {
            return false
        }

        // 3. Reject severe truncation on medium/long transcripts (e.g. token-cap cutoff).
        let inputWords = trimmedInput.split(whereSeparator: \.isWhitespace)
        let outputWords = trimmedOutput.split(whereSeparator: \.isWhitespace)
        if inputWords.count >= 10 {
            let minExpectedWords = max(3, Int(Double(inputWords.count) * 0.45))
            if outputWords.count < minExpectedWords {
                return false
            }
        }

        return true
    }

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
