import Foundation

public struct VocabularyEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    /// Desired canonical word or phrase (e.g. "Altora", "Caden Li", "NanoFlow", "caden@altora.ai").
    public var term: String
    /// Optional explicit spoken variants / triggers to always replace with `term`
    /// (e.g. ["al tora", "el tora", "altorra"] or ["my email"]).
    public var aliases: [String]
    /// Automatically match close phonetic/spelling variants of `term` (e.g. "Kaden" -> "Caden").
    public var autoMatchSimilar: Bool
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        term: String,
        aliases: [String] = [],
        autoMatchSimilar: Bool = true,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        self.aliases = Self.normalizeAliases(aliases)
        self.autoMatchSimilar = autoMatchSimilar
        self.isEnabled = isEnabled
    }

    public static func normalizeAliases(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public static func parseAliasList(_ commaSeparated: String) -> [String] {
        let parts = commaSeparated.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" })
        return normalizeAliases(parts.map(String.init))
    }
}

public enum VocabularyStore {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NanoFlow", isDirectory: true)
            .appendingPathComponent("vocabulary.json", isDirectory: false)
    }

    public static func load(from url: URL = defaultURL) -> [VocabularyEntry] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        return (try? JSONDecoder().decode([VocabularyEntry].self, from: data)) ?? []
    }

    public static func save(_ entries: [VocabularyEntry], to url: URL = defaultURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: url, options: [.atomic])
    }
}

// MARK: - Vocabulary Replacement Engine

public enum VocabularyProcessor {
    private struct WordToken {
        let fullRange: Range<String.Index>
        let coreText: String
        let lowerCore: String
        let alphaCore: String
        let possessiveSuffix: String
    }

    private struct CompiledRule {
        let replacement: String
        let triggerWords: [String]
        let triggerAlphaJoined: String
        let phoneticKey: String
        let isExplicitAlias: Bool
        let allowFuzzy: Bool
        let wordSpanMin: Int
        let wordSpanMax: Int
    }

    /// Applies enabled vocabulary rules (explicit alias hot-swaps, compound/casing normalization,
    /// and safe phonetic/fuzzy proper-noun matching) while preserving whitespace, punctuation, and possessives.
    public static func apply(to text: String, entries: [VocabularyEntry]) -> String {
        guard !text.isEmpty else { return text }
        let enabledEntries = entries.filter { $0.isEnabled && !$0.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !enabledEntries.isEmpty else { return text }

        let tokens = tokenizeWords(in: text)
        guard !tokens.isEmpty else { return text }

        let rules = compileRules(from: enabledEntries)
        guard !rules.isEmpty else { return text }

        var output = String()
        output.reserveCapacity(text.count + 16)
        var cursor = text.startIndex
        var tokenIndex = 0

        while tokenIndex < tokens.count {
            if let match = bestMatch(startingAt: tokenIndex, tokens: tokens, in: text, rules: rules) {
                let firstToken = tokens[tokenIndex]
                let lastToken = tokens[match.endIndex]

                output.append(contentsOf: text[cursor..<firstToken.fullRange.lowerBound])
                output.append(match.replacement)
                output.append(lastToken.possessiveSuffix)

                cursor = lastToken.fullRange.upperBound
                tokenIndex = match.endIndex + 1
            } else {
                tokenIndex += 1
            }
        }

        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }

    /// Produces a compact vocabulary hint string for optional LLM smart formatting.
    public static func promptHintList(from entries: [VocabularyEntry], maxItems: Int = 60) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for entry in entries where entry.isEnabled {
            let trimmed = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
                if result.count >= maxItems { break }
            }
        }
        return result
    }

    // MARK: - Tokenization

    private static func tokenizeWords(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = text.startIndex

        while index < text.endIndex {
            if isWordStartChar(text[index]) {
                let start = index
                var end = text.index(after: index)
                while end < text.endIndex {
                    let ch = text[end]
                    if ch.isLetter || ch.isNumber {
                        end = text.index(after: end)
                    } else if isInternalApostrophe(ch) {
                        let next = text.index(after: end)
                        if next < text.endIndex, text[next].isLetter {
                            end = text.index(after: next)
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }

                let raw = String(text[start..<end])
                let (core, possessive) = stripPossessiveSuffix(raw)
                let lowerCore = core.lowercased()
                let alphaCore = asciiAlphaLowercased(core)

                if !core.isEmpty {
                    tokens.append(WordToken(
                        fullRange: start..<end,
                        coreText: core,
                        lowerCore: lowerCore,
                        alphaCore: alphaCore,
                        possessiveSuffix: possessive
                    ))
                }
                index = end
            } else {
                index = text.index(after: index)
            }
        }

        return tokens
    }

    private static func isWordStartChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    private static func isInternalApostrophe(_ ch: Character) -> Bool {
        ch == "'" || ch == "\u{2019}"
    }

    private static func stripPossessiveSuffix(_ word: String) -> (core: String, suffix: String) {
        if word.count > 2 {
            if word.hasSuffix("'s") || word.hasSuffix("'S") {
                return (String(word.dropLast(2)), String(word.suffix(2)))
            }
            if word.hasSuffix("\u{2019}s") || word.hasSuffix("\u{2019}S") {
                return (String(word.dropLast(2)), String(word.suffix(2)))
            }
        }
        return (word, "")
    }

    private static func isJoinableSeparator(_ slice: Substring) -> Bool {
        guard !slice.isEmpty else { return true }
        for scalar in slice.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "-" || scalar == "\u{2010}" || scalar == "\u{2013}" {
                continue
            }
            return false
        }
        return true
    }

    // MARK: - Rule Compilation

    private static func compileRules(from entries: [VocabularyEntry]) -> [CompiledRule] {
        var rules: [CompiledRule] = []

        for entry in entries {
            let canonical = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !canonical.isEmpty else { continue }

            // 1. Explicit aliases first (highest priority, exact case-insensitive match).
            for alias in entry.aliases {
                let aliasTokens = splitRuleWords(alias)
                guard !aliasTokens.isEmpty else { continue }
                let joined = aliasTokens.map(asciiAlphaLowercased).joined()
                rules.append(CompiledRule(
                    replacement: canonical,
                    triggerWords: aliasTokens,
                    triggerAlphaJoined: joined,
                    phoneticKey: phoneticKey(joined),
                    isExplicitAlias: true,
                    allowFuzzy: false,
                    wordSpanMin: aliasTokens.count,
                    wordSpanMax: aliasTokens.count
                ))
            }

            // 2. Canonical term itself (casing, compound spacing like "nano flow" <-> "NanoFlow",
            //    and optional phonetic/fuzzy matching).
            let termTokens = splitRuleWords(canonical)
            let camelParts = splitCamelCaseWords(canonical)
            let joinedAlpha = asciiAlphaLowercased(canonical)
            let baseWordCount = max(1, termTokens.count)
            let maxSpan = max(baseWordCount, max(camelParts.count, joinedAlpha.count >= 6 ? 2 : 1))

            if !termTokens.isEmpty {
                rules.append(CompiledRule(
                    replacement: canonical,
                    triggerWords: termTokens,
                    triggerAlphaJoined: joinedAlpha,
                    phoneticKey: phoneticKey(joinedAlpha),
                    isExplicitAlias: false,
                    allowFuzzy: entry.autoMatchSimilar && joinedAlpha.count >= 4,
                    wordSpanMin: 1,
                    wordSpanMax: min(maxSpan, 4)
                ))
            }
        }

        return rules
    }

    private static func splitRuleWords(_ text: String) -> [String] {
        tokenizeWords(in: text).map(\.lowerCore)
    }

    private static func splitCamelCaseWords(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var previousWasLower = false
        for ch in text {
            if ch.isLetter || ch.isNumber {
                if ch.isUppercase && previousWasLower && !current.isEmpty {
                    parts.append(current.lowercased())
                    current = String(ch)
                } else {
                    current.append(ch)
                }
                previousWasLower = ch.isLowercase
            } else {
                if !current.isEmpty {
                    parts.append(current.lowercased())
                    current = ""
                }
                previousWasLower = false
            }
        }
        if !current.isEmpty {
            parts.append(current.lowercased())
        }
        return parts
    }

    // MARK: - Matching

    private struct MatchCandidate {
        let endIndex: Int
        let replacement: String
        let priority: Int // Higher is better: 3 = explicit alias, 2 = exact/compound term, 1 = phonetic/fuzzy
        let spanLength: Int
        let score: Double
    }

    private static func bestMatch(
        startingAt start: Int,
        tokens: [WordToken],
        in text: String,
        rules: [CompiledRule]
    ) -> MatchCandidate? {
        // Compute max reachable span with joinable separators (space/hyphen only; never across punctuation).
        let maxPossibleSpan = min(4, tokens.count - start)
        var maxJoinableSpan = 1
        while maxJoinableSpan < maxPossibleSpan {
            let prevEnd = tokens[start + maxJoinableSpan - 1].fullRange.upperBound
            let nextStart = tokens[start + maxJoinableSpan].fullRange.lowerBound
            if isJoinableSeparator(text[prevEnd..<nextStart]) {
                maxJoinableSpan += 1
            } else {
                break
            }
        }

        var best: MatchCandidate?

        for span in stride(from: maxJoinableSpan, through: 1, by: -1) {
            let end = start + span - 1
            // Never swallow a possessive inside the middle of a multi-word span.
            if span > 1 {
                var hasInternalPossessive = false
                for i in start..<end where !tokens[i].possessiveSuffix.isEmpty {
                    hasInternalPossessive = true
                    break
                }
                if hasInternalPossessive { continue }
            }

            let spanLowerWords = (start...end).map { tokens[$0].lowerCore }
            let spanAlphaJoined = (start...end).map { tokens[$0].alphaCore }.joined()
            guard !spanAlphaJoined.isEmpty else { continue }
            let spanPhonetic = phoneticKey(spanAlphaJoined)

            for rule in rules {
                guard span >= rule.wordSpanMin && span <= rule.wordSpanMax else { continue }

                // Tier 3: Explicit alias exact word-sequence match.
                if rule.isExplicitAlias {
                    if spanLowerWords == rule.triggerWords {
                        let candidate = MatchCandidate(
                            endIndex: end,
                            replacement: rule.replacement,
                            priority: 3,
                            spanLength: span,
                            score: 1.0
                        )
                        best = pickBetter(best, candidate)
                    }
                    continue
                }

                // Tier 2: Exact canonical word-sequence or compound-joined match
                // (e.g. "nano flow" / "nanoflow" -> "NanoFlow", "core ml" -> "Core ML").
                if spanLowerWords == rule.triggerWords ||
                    (!rule.triggerAlphaJoined.isEmpty && spanAlphaJoined == rule.triggerAlphaJoined) {
                    // For single-word exact match, only replace if casing/text actually differs or span matches.
                    let candidate = MatchCandidate(
                        endIndex: end,
                        replacement: rule.replacement,
                        priority: 2,
                        spanLength: span,
                        score: 1.0
                    )
                    best = pickBetter(best, candidate)
                    continue
                }

                // Tier 1: Safe phonetic / fuzzy proper-noun matching.
                guard rule.allowFuzzy else { continue }
                if let fuzzyScore = matchFuzzy(
                    spanLowerWords: spanLowerWords,
                    spanAlphaJoined: spanAlphaJoined,
                    spanPhonetic: spanPhonetic,
                    rule: rule
                ) {
                    let candidate = MatchCandidate(
                        endIndex: end,
                        replacement: rule.replacement,
                        priority: 1,
                        spanLength: span,
                        score: fuzzyScore
                    )
                    best = pickBetter(best, candidate)
                }
            }
        }

        return best
    }

    private static func pickBetter(_ current: MatchCandidate?, _ next: MatchCandidate) -> MatchCandidate {
        guard let current else { return next }
        if next.priority != current.priority {
            return next.priority > current.priority ? next : current
        }
        if next.spanLength != current.spanLength {
            return next.spanLength > current.spanLength ? next : current
        }
        return next.score > current.score ? next : current
    }

    private static func matchFuzzy(
        spanLowerWords: [String],
        spanAlphaJoined: String,
        spanPhonetic: String,
        rule: CompiledRule
    ) -> Double? {
        let target = rule.triggerAlphaJoined
        guard target.count >= 4, spanAlphaJoined.count >= 4 else { return nil }

        // Guard against overwriting common English words with fuzzy matches.
        if spanLowerWords.count == 1 {
            if commonEnglishWords.contains(spanLowerWords[0]) {
                return nil
            }
        } else {
            // For multi-word spans (e.g. "el tora" -> "Altora"), never fuzzily merge if every word
            // is a common English word (prevents phrases like "at our" or "on the" from mutating).
            if spanLowerWords.allSatisfy({ commonEnglishWords.contains($0) || functionWords.contains($0) }) {
                return nil
            }
        }

        let lengthDiff = abs(spanAlphaJoined.count - target.count)
        guard lengthDiff <= 2 else { return nil }

        let distance = levenshtein(spanAlphaJoined, target)
        let maxLen = max(spanAlphaJoined.count, target.count)
        let similarity = 1.0 - (Double(distance) / Double(maxLen))

        // Require matching initial phonetic bucket (e.g. K/C/Q match, A/E/I/O/U vowel-initial match).
        guard let p1 = spanPhonetic.first, let p2 = rule.phoneticKey.first, p1 == p2 else {
            return nil
        }

        // Case A: Exact phonetic key match (e.g. "kaden"/"kayden"/"caiden" -> "Caden",
        //         "el tora"/"altorra" -> "Altora", "sanora"/"senora" -> "Sonora", "whisper flow" -> "Wispr Flow").
        if spanPhonetic == rule.phoneticKey && distance <= 2 && similarity >= 0.65 {
            return 0.90 + similarity * 0.10
        }

        // Case B: Single-character edit on 5+ char words (e.g. "superbase" -> "Supabase", "altoura" -> "Altora").
        if maxLen >= 5 && distance == 1 && similarity >= 0.80 {
            return 0.85 + similarity * 0.10
        }

        // Case C: Two-character edit on long 8+ char names with close phonetic skeleton.
        if maxLen >= 8 && distance <= 2 && similarity >= 0.75 && levenshtein(spanPhonetic, rule.phoneticKey) <= 1 {
            return 0.80 + similarity * 0.10
        }

        return nil
    }

    // MARK: - Phonetic & Distance Helpers

    public static func asciiAlphaLowercased(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var result = String()
        result.reserveCapacity(folded.count)
        for ch in folded where ch.isASCII && ch.isLetter {
            result.append(ch)
        }
        return result
    }

    /// Lightweight English phonetic key tailored for ASR proper-noun variations
    /// (C/K/Q, PH/F, WH/W, silent E, Y/I, double letters, unstressed vowels).
    public static func phoneticKey(_ raw: String) -> String {
        let s = asciiAlphaLowercased(raw)
        guard !s.isEmpty else { return "" }

        // Normalize common multi-letter English phonetic clusters.
        var normalized = s
            .replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "wh", with: "w")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "qu", with: "k")
            .replacingOccurrences(of: "sh", with: "x")
            .replacingOccurrences(of: "ch", with: "x")
            .replacingOccurrences(of: "th", with: "t")
            .replacingOccurrences(of: "kn", with: "n")
            .replacingOccurrences(of: "wr", with: "r")
            .replacingOccurrences(of: "gh", with: "")

        // Collapse trailing silent 'e' on longer words.
        if normalized.count > 3 && normalized.hasSuffix("e") {
            normalized.removeLast()
        }

        let chars = Array(normalized)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var previousMapped: Character? = nil

        for (i, ch) in chars.enumerated() {
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let mapped: Character?
            switch ch {
            case "a", "e", "i", "o", "u", "y":
                // Keep a single canonical marker for vowel-initial words, drop medial/trailing vowels.
                mapped = (i == 0) ? "A" : nil
            case "c":
                if next == "e" || next == "i" || next == "y" {
                    mapped = "S"
                } else {
                    mapped = "K"
                }
            case "k", "q":
                mapped = "K"
            case "g":
                if next == "e" || next == "i" || next == "y" {
                    mapped = "J"
                } else {
                    mapped = "K"
                }
            case "j":
                mapped = "J"
            case "d", "t":
                mapped = "T"
            case "b", "p":
                mapped = "P"
            case "f", "v":
                mapped = "F"
            case "s", "z":
                mapped = "S"
            case "m", "n":
                mapped = (ch == "m") ? "M" : "N"
            case "l":
                mapped = "L"
            case "r":
                mapped = "R"
            case "w":
                mapped = "W"
            case "x":
                mapped = "X"
            case "h":
                mapped = (i == 0) ? "H" : nil
            default:
                mapped = nil
            }

            if let mapped {
                if previousMapped != mapped {
                    out.append(mapped)
                }
                previousMapped = mapped
            } else {
                // Vowel or silent separator resets adjacent-duplicate collapsing
                // so consonant-vowel-consonant (e.g. p-a-b in Supabase, n-a-n in Nano) stays distinct.
                previousMapped = nil
            }
        }

        return String(out)
    }

    public static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)

        for (i, ca) in a.enumerated() {
            current[0] = i + 1
            for (j, cb) in b.enumerated() {
                let cost = (ca == cb) ? 0 : 1
                current[j + 1] = min(
                    previous[j + 1] + 1,
                    current[j] + 1,
                    previous[j] + cost
                )
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    // MARK: - Stopword Guards

    private static let functionWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "is", "it", "or", "as", "be", "by",
        "we", "he", "so", "no", "do", "go", "up", "if", "my", "me", "us", "for", "and", "but",
        "not", "you", "are", "all", "can", "had", "her", "was", "one", "our", "out", "has",
        "his", "how", "its", "may", "new", "now", "old", "see", "two", "way", "who", "did",
        "get", "let", "put", "say", "she", "too", "use", "i", "im", "am", "of", "off", "per",
        "via", "yet", "nor"
    ]

    private static let commonEnglishWords: Set<String> = [
        "about", "above", "across", "action", "actually", "after", "again", "against", "almost",
        "alone", "along", "already", "also", "alter", "always", "among", "another", "answer",
        "anyone", "anything", "around", "asked", "away", "back", "based", "because", "become",
        "been", "before", "began", "begin", "behind", "being", "below", "best", "better",
        "between", "both", "bring", "build", "built", "business", "call", "called", "came",
        "cannot", "card", "care", "case", "change", "check", "children", "city", "clean",
        "clear", "close", "code", "come", "coming", "common", "company", "complete", "control",
        "copy", "could", "country", "course", "create", "current", "data", "date", "days",
        "deal", "deep", "design", "detail", "different", "does", "doing", "done", "dont",
        "down", "during", "each", "early", "easy", "either", "else", "email", "enough",
        "enter", "even", "ever", "every", "everyone", "everything", "example", "exist",
        "expect", "experience", "fact", "fall", "family", "fast", "feel", "felt", "file",
        "files", "fill", "final", "find", "fine", "first", "five", "flow", "focus", "follow",
        "food", "form", "format", "found", "four", "free", "friend", "from", "front", "full",
        "further", "future", "game", "gave", "general", "getting", "give", "given", "glass",
        "global", "goes", "going", "good", "google", "great", "green", "group", "grow",
        "guess", "half", "hand", "happen", "happy", "hard", "have", "having", "head", "health",
        "hear", "heard", "heart", "help", "here", "high", "hold", "home", "hope", "hour",
        "hours", "house", "however", "human", "idea", "ideas", "image", "impact", "important",
        "include", "including", "increase", "index", "info", "input", "inside", "instead",
        "into", "issue", "issues", "item", "items", "itself", "join", "just", "keep", "kept",
        "kind", "knew", "know", "known", "land", "language", "large", "last", "late", "later",
        "launch", "lead", "learn", "least", "leave", "left", "less", "letter", "level", "life",
        "light", "like", "likely", "line", "link", "list", "listen", "little", "live", "load",
        "local", "lock", "long", "look", "looking", "looks", "lose", "lost", "love", "lower",
        "machine", "made", "mail", "main", "major", "make", "making", "many", "mark", "market",
        "match", "matter", "maybe", "mean", "means", "meet", "meeting", "member", "memory",
        "menu", "message", "might", "million", "mind", "mine", "minute", "minutes", "miss",
        "mode", "model", "models", "moment", "money", "month", "months", "more", "morning",
        "most", "mostly", "move", "much", "music", "must", "myself", "name", "names", "native",
        "near", "need", "needed", "needs", "neither", "network", "never", "next", "nice",
        "night", "nine", "none", "normal", "north", "note", "notes", "nothing", "notice",
        "number", "object", "offer", "office", "often", "okay", "once", "only", "onto", "open",
        "option", "options", "order", "other", "others", "otherwise", "ought", "outside",
        "over", "owner", "page", "pages", "paid", "pair", "panel", "paper", "part", "parts",
        "party", "pass", "past", "paste", "path", "pause", "payment", "people", "percent",
        "perfect", "perhaps", "period", "person", "personal", "phone", "photo", "pick", "piece",
        "place", "plan", "play", "please", "plus", "point", "points", "policy", "possible",
        "post", "power", "present", "press", "pretty", "price", "print", "private", "probably",
        "problem", "process", "product", "profile", "program", "project", "prompt", "public",
        "pull", "push", "quality", "question", "quick", "quickly", "quiet", "quite", "quote",
        "raise", "range", "rate", "rather", "reach", "read", "reading", "ready", "real",
        "really", "reason", "receive", "recent", "record", "reduce", "region", "release",
        "remain", "remember", "remove", "repeat", "replace", "reply", "report", "request",
        "require", "research", "reset", "resolve", "resource", "response", "rest", "result",
        "results", "return", "review", "right", "room", "root", "round", "route", "rule",
        "rules", "running", "runs", "safe", "said", "same", "sample", "save", "saved", "scale",
        "scene", "schedule", "school", "score", "screen", "script", "search", "season", "second",
        "section", "secure", "security", "seem", "seems", "seen", "select", "self", "sell",
        "send", "sending", "sense", "sent", "sentence", "separate", "series", "serious", "serve",
        "server", "service", "session", "setting", "settings", "seven", "several", "share",
        "sheet", "shift", "ship", "short", "shot", "should", "show", "shown", "shows", "shut",
        "side", "sign", "signal", "simple", "simply", "since", "single", "site", "size", "skip",
        "sleep", "slide", "slow", "small", "smart", "smooth", "snap", "social", "software",
        "solid", "solution", "solve", "some", "somebody", "somehow", "someone", "something",
        "sometimes", "somewhat", "soon", "sorry", "sort", "sound", "sounds", "source", "south",
        "space", "speak", "special", "specific", "speech", "speed", "spend", "spent", "split",
        "spoken", "spot", "spring", "square", "stack", "staff", "stage", "stand", "standard",
        "start", "started", "starting", "state", "statement", "status", "stay", "step", "steps",
        "still", "stock", "stop", "store", "story", "straight", "stream", "street", "strong",
        "structure", "student", "studio", "study", "stuff", "style", "subject", "submit",
        "success", "such", "suddenly", "suggest", "suit", "summary", "summer", "super", "supply",
        "support", "suppose", "sure", "surface", "switch", "sync", "system", "table", "take",
        "taken", "taking", "talk", "talking", "target", "task", "tasks", "team", "tech", "tell",
        "telling", "template", "tend", "term", "terms", "test", "testing", "text", "than",
        "thank", "thanks", "that", "their", "them", "theme", "themselves", "then", "theory",
        "there", "these", "they", "thing", "things", "think", "thinking", "third", "this",
        "those", "though", "thought", "thousand", "thread", "three", "through", "throw", "thus",
        "ticket", "tight", "time", "timeline", "timer", "times", "timing", "tiny", "title",
        "today", "together", "toggle", "token", "tokens", "told", "tomorrow", "tone", "tonight",
        "took", "tool", "tools", "topic", "total", "touch", "tough", "toward", "town", "track",
        "trade", "traffic", "train", "transfer", "travel", "treat", "tree", "trend", "trial",
        "tried", "trigger", "trim", "trip", "trouble", "true", "truly", "trust", "truth",
        "trying", "turn", "turned", "twenty", "twice", "type", "typing", "ultra", "unable",
        "under", "understand", "unit", "united", "unless", "unlike", "until", "update", "updated",
        "upload", "upon", "upper", "urban", "usage", "used", "useful", "user", "users", "using",
        "usual", "usually", "valid", "value", "values", "variable", "various", "version", "very",
        "video", "view", "views", "virtual", "visit", "visual", "voice", "volume", "vote", "wait",
        "waiting", "wake", "walk", "wall", "want", "wanted", "wants", "warm", "warn", "warning",
        "watch", "water", "wave", "ways", "weak", "wear", "weather", "website", "week", "weekend",
        "weeks", "weight", "welcome", "well", "went", "were", "west", "what", "whatever", "wheel",
        "when", "whenever", "where", "whereas", "whether", "which", "while", "white", "whole",
        "whom", "whose", "wide", "wife", "wild", "will", "willing", "wind", "window", "windows",
        "wine", "wing", "winner", "winter", "wire", "wise", "wish", "with", "within", "without",
        "woman", "women", "wonder", "wood", "word", "words", "work", "worked", "worker",
        "working", "works", "world", "worry", "worse", "worst", "worth", "would", "wrap", "write",
        "writer", "writing", "written", "wrong", "wrote", "yard", "yeah", "year", "years",
        "yellow", "yesterday", "yield", "young", "your", "yours", "yourself", "zero", "zone"
    ]
}
