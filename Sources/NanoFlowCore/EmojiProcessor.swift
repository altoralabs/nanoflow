import Foundation

/// Fast, zero-latency deterministic converter for spoken emoji phrases (e.g. "smiley face" -> "😊")
/// with false-positive guards for literal mentions and cleanup of awkward ASR punctuation.
public enum EmojiProcessor {
    private struct WordToken {
        let range: Range<String.Index>
        let lower: String
    }

    private struct Match {
        let endTokenIndex: Int
        let emoji: String
        let usedExplicitEmojiWord: Bool
    }

    /// Replaces spoken emoji phrases with their Unicode emoji equivalents and tidies adjacent
    /// ASR punctuation (such as `"Sounds good, smiley face."` -> `"Sounds good 😊"`).
    public static func apply(to text: String) -> String {
        guard !text.isEmpty else { return text }

        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return text }

        var output = String()
        output.reserveCapacity(text.count)

        var cursor = text.startIndex
        var i = 0
        var didReplace = false

        while i < tokens.count {
            if let match = bestMatch(startingAt: i, tokens: tokens, in: text) {
                let firstToken = tokens[i]
                let lastToken = tokens[match.endTokenIndex]

                // Guard standalone phrases (without the word "emoji") when preceded by a determiner
                // such as "a smiley face" or "the thumbs up" so literal references stay intact.
                if !match.usedExplicitEmojiWord, i > 0 {
                    let prevToken = tokens[i - 1]
                    if isJoinableSeparator(text[prevToken.range.upperBound..<firstToken.range.lowerBound]),
                       literalPrecedingWords.contains(prevToken.lower) {
                        i += 1
                        continue
                    }
                }

                didReplace = true

                // Emit text before the matched phrase, cleaning stray comma right before the emoji.
                let prefixSlice = text[cursor..<firstToken.range.lowerBound]
                appendCleaningLeadingSeparator(prefixSlice, into: &output)

                // Ensure a single space before the emoji if immediately preceded by a word or sentence punctuation.
                if let lastChar = output.last,
                   !lastChar.isWhitespace,
                   lastChar != "(", lastChar != "[", lastChar != "\"", lastChar != "\u{201C}", lastChar != "\n" {
                    output.append(" ")
                }

                output.append(match.emoji)

                // Consume an awkward single trailing period immediately following a spoken emoji
                // (e.g. "Sounds good, smiley face." -> "Sounds good 😊"), while preserving ellipses ("...")
                // and expressive punctuation ("!", "?").
                var nextCursor = lastToken.range.upperBound
                if nextCursor < text.endIndex, text[nextCursor] == "." {
                    let afterPeriod = text.index(after: nextCursor)
                    let isEllipsis = afterPeriod < text.endIndex && text[afterPeriod] == "."
                    if !isEllipsis {
                        nextCursor = afterPeriod
                    }
                }

                cursor = nextCursor
                i = match.endTokenIndex + 1
            } else {
                i += 1
            }
        }

        guard didReplace else {
            return cleanStrayCommasBeforeEmojis(text)
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return cleanStrayCommasBeforeEmojis(output.trimmingCharacters(in: .whitespaces))
    }

    /// Removes awkward commas directly preceding an emoji (e.g. `"today, 😊"` -> `"today 😊"`),
    /// which small LLMs sometimes leave behind when replacing `"today, smiley face"`.
    private static func cleanStrayCommasBeforeEmojis(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) else {
            return text
        }
        let chars = Array(text)
        var result: [Character] = []
        result.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "," {
                var j = i + 1
                while j < chars.count && (chars[j] == " " || chars[j] == "\t") {
                    j += 1
                }
                if j < chars.count, isEmojiCharacter(chars[j]) {
                    if let last = result.last, !last.isWhitespace {
                        result.append(" ")
                    }
                    i = j
                    continue
                }
            }
            result.append(chars[i])
            i += 1
        }
        return String(result)
    }

    private static func isEmojiCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation ||
            (scalar.properties.isEmoji && scalar.value >= 0x2600)
        }
    }

    /// Returns `true` when the text likely contains a spoken emoji cue (used so short phrases
    /// like `"Smiley face."` or `"Fire emoji"` are never skipped).
    public static func containsEmojiCue(_ text: String) -> Bool {
        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return false }
        for token in tokens where emojiCueWords.contains(token.lower) {
            return true
        }
        return false
    }

    // MARK: - Tokenization & Matching

    private static func tokenize(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isLetter || ch.isNumber {
                let start = idx
                var end = text.index(after: idx)
                while end < text.endIndex {
                    let next = text[end]
                    if next.isLetter || next.isNumber {
                        end = text.index(after: end)
                    } else if (next == "'" || next == "\u{2019}") {
                        let afterApos = text.index(after: end)
                        if afterApos < text.endIndex, text[afterApos].isLetter {
                            end = text.index(after: afterApos)
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }
                let word = String(text[start..<end])
                    .replacingOccurrences(of: "\u{2019}", with: "'")
                    .lowercased()
                tokens.append(WordToken(range: start..<end, lower: word))
                idx = end
            } else {
                idx = text.index(after: idx)
            }
        }

        return tokens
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

    private static func bestMatch(startingAt start: Int, tokens: [WordToken], in text: String) -> Match? {
        let maxPossibleSpan = min(6, tokens.count - start)
        var maxJoinableSpan = 1
        while maxJoinableSpan < maxPossibleSpan {
            let prevEnd = tokens[start + maxJoinableSpan - 1].range.upperBound
            let nextStart = tokens[start + maxJoinableSpan].range.lowerBound
            if isJoinableSeparator(text[prevEnd..<nextStart]) {
                maxJoinableSpan += 1
            } else {
                break
            }
        }

        // Longest-match-first so "smiley face emoji" beats "smiley face" and
        // "upside down smiley face" beats "smiley face".
        for span in stride(from: maxJoinableSpan, through: 1, by: -1) {
            let end = start + span - 1
            let words = (start...end).map { tokens[$0].lower }
            let phrase = words.joined(separator: " ")

            if let emoji = explicitEmojiPhrases[phrase] {
                return Match(endTokenIndex: end, emoji: emoji, usedExplicitEmojiWord: true)
            }

            if words.last == "emoji", words.count >= 2 {
                let stem = words.dropLast().joined(separator: " ")
                if let emoji = standalonePhrases[stem] {
                    return Match(endTokenIndex: end, emoji: emoji, usedExplicitEmojiWord: true)
                }
            }

            if let emoji = standalonePhrases[phrase] {
                return Match(endTokenIndex: end, emoji: emoji, usedExplicitEmojiWord: false)
            }
        }

        return nil
    }

    /// Appends `slice` into `output`, stripping an immediately trailing comma + horizontal spaces
    /// (e.g. `"Sounds good, "` -> `"Sounds good"`) so `"Sounds good, smiley face."` becomes
    /// `"Sounds good 😊"` instead of `"Sounds good, 😊"`.
    private static func appendCleaningLeadingSeparator(_ slice: Substring, into output: inout String) {
        var end = slice.endIndex
        // Trim trailing horizontal spaces first to inspect preceding punctuation.
        var trimmedEnd = end
        while trimmedEnd > slice.startIndex {
            let prev = slice.index(before: trimmedEnd)
            if slice[prev] == " " || slice[prev] == "\t" {
                trimmedEnd = prev
            } else {
                break
            }
        }

        if trimmedEnd > slice.startIndex {
            let punctIdx = slice.index(before: trimmedEnd)
            if slice[punctIdx] == "," {
                end = punctIdx
            }
        }

        output.append(contentsOf: slice[slice.startIndex..<end])

        // Trim any extra trailing horizontal spaces; caller inserts a single space before the emoji.
        while let last = output.last, last == " " || last == "\t" {
            output.removeLast()
        }
    }

    // MARK: - Curated Phrase Tables

    private static let literalPrecedingWords: Set<String> = [
        "a", "an", "the", "that", "this", "his", "her", "their", "your", "my", "our", "with", "of",
    ]

    private static let emojiCueWords: Set<String> = [
        "emoji", "smiley", "smile", "smiling", "winky", "wink", "winking", "frowny",
        "face", "thumbs", "heart", "laughing", "crying", "blushing", "kissy",
        "smirking", "grinning", "facepalm", "shrug", "eyeroll", "sunglasses",
    ]

    /// Unambiguous spoken emoticon/emoji phrases that convert even without saying "emoji".
    private static let standalonePhrases: [String: String] = [
        // Smiles & friendly faces
        "smiley face": "😊",
        "smile face": "😊",
        "smiling face": "😊",
        "happy face": "😊",
        "warm smile": "😊",
        "slight smile": "🙂",
        "slightly smiling face": "🙂",
        "big smile": "😁",
        "grinning face": "😀",
        "beaming face": "😁",
        "blushing face": "☺️",
        "hugging face": "🤗",
        "relieved face": "😌",
        "upside down smiley": "🙃",
        "upside down smiley face": "🙃",
        "upside down face": "🙃",
        "melting face": "🫠",

        // Winks, affection, laughs
        "winky face": "😉",
        "wink face": "😉",
        "winking face": "😉",
        "smirking face": "😏",
        "smirk face": "😏",
        "kissy face": "😘",
        "blowing a kiss": "😘",
        "heart eyes": "😍",
        "smiling face with heart eyes": "😍",
        "crying laughing": "😂",
        "laughing crying": "😂",
        "crying laughing face": "😂",
        "laughing crying face": "😂",
        "laughing face": "😂",
        "face with tears of joy": "😂",
        "tears of joy": "😂",
        "rolling on the floor laughing": "🤣",
        "sweat smile": "😅",
        "nervous smile": "😅",
        "nervous laugh": "😅",

        // Expressive / reaction faces
        "sad face": "🙁",
        "frowny face": "🙁",
        "crying face": "😢",
        "loudly crying": "😭",
        "loudly crying face": "😭",
        "sobbing face": "😭",
        "pleading face": "🥺",
        "puppy eyes": "🥺",
        "thinking face": "🤔",
        "cool face": "😎",
        "sunglasses face": "😎",
        "nerd face": "🤓",
        "angry face": "😠",
        "mad face": "😠",
        "surprised face": "😮",
        "shocked face": "😱",
        "screaming face": "😱",
        "grimacing face": "😬",
        "awkward face": "😬",
        "sleeping face": "😴",
        "rolling eyes": "🙄",
        "eye roll": "🙄",
        "eyeroll": "🙄",
        "raised eyebrow": "🤨",
        "zipper mouth": "🤐",
        "mind blown": "🤯",
        "exploding head": "🤯",
        "saluting face": "🫡",
        "facepalm": "🤦",
        "face palm": "🤦",
        "shrugging": "🤷",

        // Hands & gestures
        "thumbs up": "👍",
        "thumbs down": "👎",
        "clapping hands": "👏",
        "praying hands": "🙏",
        "folded hands": "🙏",
        "waving hand": "👋",
        "peace sign": "✌️",
        "fingers crossed": "🤞",
        "chef's kiss": "🤌",
        "chefs kiss": "🤌",

        // Hearts & classic icons
        "red heart": "❤️",
        "broken heart": "💔",
        "sparkling heart": "💖",
        "party popper": "🎉",
    ]

    /// Spoken phrases that require the explicit `"emoji"` suffix to avoid false positives
    /// on ordinary English words like "fire", "heart", "rocket", or "star".
    private static let explicitEmojiPhrases: [String: String] = [
        "smile emoji": "😊",
        "smiley emoji": "😊",
        "happy emoji": "😊",
        "wink emoji": "😉",
        "winky emoji": "😉",
        "sad emoji": "🙁",
        "frown emoji": "🙁",
        "cry emoji": "😢",
        "crying emoji": "😢",
        "sob emoji": "😭",
        "laugh emoji": "😂",
        "laughing emoji": "😂",
        "joy emoji": "😂",
        "rofl emoji": "🤣",
        "blush emoji": "☺️",
        "hug emoji": "🤗",
        "hugging emoji": "🤗",
        "kiss emoji": "😘",
        "smirk emoji": "😏",
        "sweat emoji": "😅",
        "relieved emoji": "😌",
        "think emoji": "🤔",
        "thinking emoji": "🤔",
        "cool emoji": "😎",
        "sunglasses emoji": "😎",
        "nerd emoji": "🤓",
        "angry emoji": "😠",
        "mad emoji": "😠",
        "shocked emoji": "😱",
        "surprised emoji": "😮",
        "grimace emoji": "😬",
        "sleep emoji": "😴",
        "sleeping emoji": "😴",
        "eyeroll emoji": "🙄",
        "eye roll emoji": "🙄",
        "melt emoji": "🫠",
        "melting emoji": "🫠",
        "salute emoji": "🫡",
        "shrug emoji": "🤷",
        "shrugging emoji": "🤷",
        "skull emoji": "💀",
        "dead emoji": "💀",
        "clown emoji": "🤡",
        "ghost emoji": "👻",
        "poop emoji": "💩",

        "heart emoji": "❤️",
        "love emoji": "❤️",
        "fire emoji": "🔥",
        "lit emoji": "🔥",
        "rocket emoji": "🚀",
        "party emoji": "🎉",
        "celebration emoji": "🎉",
        "tada emoji": "🎉",
        "confetti emoji": "🎊",
        "100 emoji": "💯",
        "hundred emoji": "💯",
        "one hundred emoji": "💯",
        "sparkles emoji": "✨",
        "sparkle emoji": "✨",
        "star emoji": "⭐️",
        "eyes emoji": "👀",
        "wave emoji": "👋",
        "waving emoji": "👋",
        "clap emoji": "👏",
        "clapping emoji": "👏",
        "high five emoji": "🙌",
        "raising hands emoji": "🙌",
        "pray emoji": "🙏",
        "praying emoji": "🙏",
        "please emoji": "🙏",
        "thank you emoji": "🙏",
        "thanks emoji": "🙏",
        "ok emoji": "👌",
        "okay emoji": "👌",
        "ok hand emoji": "👌",
        "peace emoji": "✌️",
        "plus one emoji": "👍",
        "minus one emoji": "👎",
        "muscle emoji": "💪",
        "flex emoji": "💪",
        "strong emoji": "💪",

        "check emoji": "✅",
        "check mark emoji": "✅",
        "checkmark emoji": "✅",
        "cross emoji": "❌",
        "cross mark emoji": "❌",
        "x emoji": "❌",
        "warning emoji": "⚠️",
        "alert emoji": "🚨",
        "lightbulb emoji": "💡",
        "light bulb emoji": "💡",
        "idea emoji": "💡",
        "coffee emoji": "☕️",
        "goat emoji": "🐐",
        "crown emoji": "👑",
        "rainbow emoji": "🌈",
        "sun emoji": "☀️",
        "moon emoji": "🌙",
        "calendar emoji": "📅",
        "pin emoji": "📌",
        "pushpin emoji": "📌",
        "lock emoji": "🔒",
        "key emoji": "🔑",
        "bell emoji": "🔔",
        "money emoji": "💰",
        "chart emoji": "📈",
        "trophy emoji": "🏆",
        "target emoji": "🎯",
        "bullseye emoji": "🎯",
        "pizza emoji": "🍕",
        "beer emoji": "🍺",
        "cheers emoji": "🥂",
        "cake emoji": "🎂",
        "birthday cake emoji": "🎂",
        "gift emoji": "🎁",
        "present emoji": "🎁",
        "dog emoji": "🐶",
        "cat emoji": "🐱",
    ]
}
