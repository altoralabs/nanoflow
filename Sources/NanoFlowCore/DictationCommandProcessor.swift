import Foundation

/// Deterministic processor for explicit spoken line/paragraph break commands
/// (e.g. "new line", "next line", "line break", "new paragraph").
/// Runs in microseconds and protects literal mentions like "add a new line".
public enum DictationCommandProcessor {
    private struct WordToken {
        let range: Range<String.Index>
        let lower: String
    }

    private struct CommandMatch {
        let endTokenIndex: Int
        let insertion: String
    }

    /// Converts spoken `"new line"` / `"new paragraph"` commands into actual `\n` / `\n\n` breaks,
    /// cleaning up stray ASR commas/periods around the spoken command and capitalizing the start
    /// of new lines/paragraphs when appropriate.
    public static func apply(to text: String) -> String {
        guard !text.isEmpty else { return text }

        let tokens = tokenize(text)
        guard !tokens.isEmpty else { return text }

        var output = String()
        output.reserveCapacity(text.count)

        var cursor = text.startIndex
        var i = 0
        var didReplace = false
        var shouldCapitalizeNextWord = false

        while i < tokens.count {
            if let match = bestCommandMatch(startingAt: i, tokens: tokens, in: text) {
                let firstToken = tokens[i]
                let lastToken = tokens[match.endTokenIndex]

                // Guard literal English phrases like "add a new line" or "on the next line".
                if i > 0 {
                    let prevToken = tokens[i - 1]
                    if isJoinableSeparator(text[prevToken.range.upperBound..<firstToken.range.lowerBound]),
                       literalPrecedingWords.contains(prevToken.lower) {
                        i += 1
                        continue
                    }
                }

                didReplace = true

                // Emit everything before the spoken command, cleaning a stray comma or trailing spaces.
                let prefixSlice = text[cursor..<firstToken.range.lowerBound]
                appendSegment(prefixSlice, capitalizeFirstLetter: shouldCapitalizeNextWord, into: &output)
                stripStrayPreCommandPunctuation(from: &output)

                output.append(match.insertion)

                // Consume an awkward single trailing comma or period right after "new line"
                // (e.g. "Hello, new line, how are you?" or "Hello. New line. How are you?").
                var nextCursor = lastToken.range.upperBound
                if nextCursor < text.endIndex {
                    let nextChar = text[nextCursor]
                    if nextChar == "," || nextChar == ";" {
                        nextCursor = text.index(after: nextCursor)
                    } else if nextChar == "." {
                        let afterPeriod = text.index(after: nextCursor)
                        let isEllipsis = afterPeriod < text.endIndex && text[afterPeriod] == "."
                        if !isEllipsis {
                            nextCursor = afterPeriod
                        }
                    }
                }

                // Skip horizontal whitespace immediately after the consumed command so the next line
                // begins cleanly at column 0.
                while nextCursor < text.endIndex && (text[nextCursor] == " " || text[nextCursor] == "\t") {
                    nextCursor = text.index(after: nextCursor)
                }

                cursor = nextCursor
                shouldCapitalizeNextWord = true
                i = match.endTokenIndex + 1
            } else {
                i += 1
            }
        }

        guard didReplace else { return text }

        let tail = text[cursor..<text.endIndex]
        appendSegment(tail, capitalizeFirstLetter: shouldCapitalizeNextWord, into: &output)

        // Trim only horizontal whitespace at the very start/end, preserving intentional leading/trailing newlines
        // (e.g. when the user dictates just "new line" or "new line, new line").
        while let first = output.first, first == " " || first == "\t" {
            output.removeFirst()
        }
        while let last = output.last, last == " " || last == "\t" {
            output.removeLast()
        }

        return output
    }

    // MARK: - Helpers

    private static func tokenize(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if ch.isLetter || ch.isNumber {
                let start = idx
                var end = text.index(after: idx)
                while end < text.endIndex, text[end].isLetter || text[end].isNumber {
                    end = text.index(after: end)
                }
                tokens.append(WordToken(range: start..<end, lower: text[start..<end].lowercased()))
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
            if scalar == " " || scalar == "\t" || scalar == "-" || scalar == "\u{2010}" {
                continue
            }
            return false
        }
        return true
    }

    private static func bestCommandMatch(
        startingAt start: Int,
        tokens: [WordToken],
        in text: String
    ) -> CommandMatch? {
        guard start + 1 < tokens.count else { return nil }
        let sep = text[tokens[start].range.upperBound..<tokens[start + 1].range.lowerBound]
        guard isJoinableSeparator(sep) else { return nil }

        let phrase = "\(tokens[start].lower) \(tokens[start + 1].lower)"
        if let insertion = commandPhrases[phrase] {
            return CommandMatch(endTokenIndex: start + 1, insertion: insertion)
        }
        return nil
    }

    /// Removes trailing horizontal spaces and a stray comma right before a line break,
    /// while preserving sentence-ending punctuation (`.`, `!`, `?`, `:`) and prior newlines.
    private static func stripStrayPreCommandPunctuation(from output: inout String) {
        while let last = output.last, last == " " || last == "\t" {
            output.removeLast()
        }
        if output.last == "," {
            output.removeLast()
            while let last = output.last, last == " " || last == "\t" {
                output.removeLast()
            }
        }
    }

    private static func appendSegment(
        _ slice: Substring,
        capitalizeFirstLetter: Bool,
        into output: inout String
    ) {
        guard !slice.isEmpty else { return }
        guard capitalizeFirstLetter else {
            output.append(contentsOf: slice)
            return
        }

        var capitalized = false
        for ch in slice {
            if !capitalized, ch.isLetter {
                output.append(ch.uppercased())
                capitalized = true
            } else {
                output.append(ch)
            }
        }
    }

    private static let commandPhrases: [String: String] = [
        "new line": "\n",
        "next line": "\n",
        "line break": "\n",
        "new paragraph": "\n\n",
        "next paragraph": "\n\n",
    ]

    private static let literalPrecedingWords: Set<String> = [
        "a", "an", "the", "this", "that", "every", "each", "one", "single", "another",
    ]
}
