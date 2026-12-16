import Foundation

/// Deterministic formatter for email greetings and sign-offs (e.g.
/// `"Dear Jan, when are we meeting? Thanks, Caden."` -> `"Dear Jan,\n\nWhen are we meeting?\n\nThanks,\nCaden."`).
/// Runs in microseconds with zero risk of altering the speaker's words or hallucinating names.
public enum EmailLayoutProcessor {
    /// Splits clear email greetings and sign-offs onto separate lines with blank lines.
    /// In `.chat` or `.code` contexts this is a no-op so casual messages like `"Hey Sam, how are you?"`
    /// stay on a single line.
    public static func apply(to text: String, context: FormattingContext) -> String {
        guard context == .email || context == .general else { return text }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        // If the speaker already inserted manual line breaks, preserve their layout untouched.
        guard !trimmed.contains("\n") else { return text }

        let signOff = extractSignOff(from: trimmed)
        let bodyBeforeSignOff = signOff?.bodyBefore ?? trimmed
        let greeting = extractGreeting(from: bodyBeforeSignOff)

        // In `.general` context (browsers/notes), only format as an email if it clearly looks like one:
        // - opens with "Dear ...", OR
        // - has both a greeting AND a sign-off, OR
        // - has a sign-off with a multi-word body.
        if context == .general {
            let isFormalDear = greeting?.greetingText.lowercased().hasPrefix("dear ") == true
            let hasBoth = (greeting != nil && signOff != nil)
            let hasClearSignOff = (signOff != nil && bodyBeforeSignOff.split(whereSeparator: \.isWhitespace).count >= 4)
            guard isFormalDear || hasBoth || hasClearSignOff else {
                return text
            }
        }

        // In `.email` context, require at least a greeting with a non-empty body or a sign-off.
        guard greeting != nil || signOff != nil else {
            return text
        }

        var sections: [String] = []
        var mainBody = bodyBeforeSignOff

        if let greeting {
            sections.append(greeting.greetingText)
            mainBody = capitalizeFirstLetter(of: greeting.remainder)
        }

        let cleanedBody = mainBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedBody.isEmpty {
            sections.append(cleanedBody)
        }

        if let signOff {
            sections.append(signOff.formattedSignOff)
        }

        guard sections.count >= 2 else { return text }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - Greeting Extraction

    private struct GreetingMatch {
        let greetingText: String
        let remainder: String
    }

    /// Matches openings like `"Dear Jan, ..."`, `"Hi Sarah, ..."`, `"Hey team, ..."`,
    /// `"Hello Dr. Lee, ..."`, `"Good morning Alex, ..."`.
    private static let greetingRegex: NSRegularExpression = {
        let pattern = #"^((?:Dear|Hi|Hey|Hello|Good\s+morning|Good\s+afternoon|Good\s+evening)(?:\s+(?:everyone|all|team|folks|there|[A-Z][A-Za-z.'-]*)){1,3},)\s+(.+)$"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static func extractGreeting(from text: String) -> GreetingMatch? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = greetingRegex.firstMatch(in: text, options: [], range: nsRange),
              let greetingRange = Range(match.range(at: 1), in: text),
              let remainderRange = Range(match.range(at: 2), in: text) else {
            return nil
        }

        let greetingText = String(text[greetingRange]).trimmingCharacters(in: .whitespaces)
        let remainder = String(text[remainderRange]).trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }

        // Avoid splitting casual phrases like "Hi there, how are you?" unless the body isn't tiny
        // or there's an explicit email context/sign-off (checked by caller).
        return GreetingMatch(greetingText: greetingText, remainder: remainder)
    }

    // MARK: - Sign-Off Extraction

    private struct SignOffMatch {
        let bodyBefore: String
        let formattedSignOff: String
    }

    /// Matches closings at the end of a message like `"Thanks, Caden."`, `"Best regards, Caden Li"`,
    /// `"Cheers, Alex."`, `"Sincerely, Sam"`.
    private static let signOffRegex: NSRegularExpression = {
        let closings = [
            "Best regards", "Kind regards", "Warm regards", "All the best",
            "Thank you", "Thanks so much", "Many thanks", "Thanks",
            "Best", "Regards", "Cheers", "Sincerely", "Warmly", "Talk soon",
        ].joined(separator: "|")
        let pattern = #"^(.+?[.!?])\s+((?:"# + closings + #"),)\s+([A-Z][A-Za-z.'-]*(?:\s+[A-Z][A-Za-z.'-]*)?)\.?$"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static func extractSignOff(from text: String) -> SignOffMatch? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = signOffRegex.firstMatch(in: text, options: [], range: nsRange),
              let bodyRange = Range(match.range(at: 1), in: text),
              let closingRange = Range(match.range(at: 2), in: text),
              let nameRange = Range(match.range(at: 3), in: text) else {
            return nil
        }

        let bodyBefore = String(text[bodyRange]).trimmingCharacters(in: .whitespaces)
        let closing = capitalizeFirstLetter(of: String(text[closingRange]).trimmingCharacters(in: .whitespaces))
        var name = String(text[nameRange]).trimmingCharacters(in: .whitespaces)
        if name.hasSuffix("."), !name.hasSuffix("Jr."), !name.hasSuffix("Sr."), name.count > 2 {
            name.removeLast()
        }
        guard !bodyBefore.isEmpty, !name.isEmpty else { return nil }

        return SignOffMatch(
            bodyBefore: bodyBefore,
            formattedSignOff: "\(closing)\n\(name)"
        )
    }

    private static func capitalizeFirstLetter(of text: String) -> String {
        guard let firstLetterIdx = text.firstIndex(where: \.isLetter) else { return text }
        var copy = text
        let upper = String(copy[firstLetterIdx]).uppercased()
        copy.replaceSubrange(firstLetterIdx...firstLetterIdx, with: upper)
        return copy
    }
}
