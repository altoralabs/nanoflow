import Foundation
import XCTest
@testable import NanoFlowCore

final class SmartFormattingTests: XCTestCase {
    // MARK: - EmojiProcessor

    func testBasicSpokenEmojisAndPunctuationCleanup() {
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Sounds good, smiley face."),
            "Sounds good 😊"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "See you soon! Smiley face."),
            "See you soon! 😊"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Let's ship this today, rocket emoji."),
            "Let's ship this today 🚀"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Thanks so much, thumbs up emoji."),
            "Thanks so much 👍"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Smiley face."),
            "😊"
        )
    }

    func testMultipleAndMultiWordEmojis() {
        XCTAssertEqual(
            EmojiProcessor.apply(to: "That was hilarious, crying laughing face, fire emoji."),
            "That was hilarious 😂 🔥"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Happy birthday party emoji cake emoji."),
            "Happy birthday 🎉 🎂"
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Everything is fine, upside down smiley face."),
            "Everything is fine 🙃"
        )
    }

    func testLiteralMentionsAreNotReplaced() {
        let literal1 = "My kid drew a smiley face on the whiteboard."
        XCTAssertEqual(EmojiProcessor.apply(to: literal1), literal1)

        let literal2 = "She gave the idea a thumbs up in the meeting."
        XCTAssertEqual(EmojiProcessor.apply(to: literal2), literal2)

        let literal3 = "We need to put out the fire before launch."
        XCTAssertEqual(EmojiProcessor.apply(to: literal3), literal3)
    }

    func testPreservesEllipsisAndQuestions() {
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Wait really, thinking face..."),
            "Wait really 🤔..."
        )
        XCTAssertEqual(
            EmojiProcessor.apply(to: "Are you coming winky face?"),
            "Are you coming 😉?"
        )
    }

    // MARK: - DictationCommandProcessor

    func testNewLineAndNewParagraphCommands() {
        XCTAssertEqual(
            DictationCommandProcessor.apply(to: "Hello, new line, how are you? New line, new line, thanks."),
            "Hello\nHow are you?\n\nThanks."
        )
        XCTAssertEqual(
            DictationCommandProcessor.apply(to: "First paragraph. New paragraph. Second paragraph."),
            "First paragraph.\n\nSecond paragraph."
        )
        XCTAssertEqual(
            DictationCommandProcessor.apply(to: "New line."),
            "\n"
        )
        XCTAssertEqual(
            DictationCommandProcessor.apply(to: "New line, new line."),
            "\n\n"
        )
        XCTAssertEqual(
            DictationCommandProcessor.apply(to: "Line one, next line, line two."),
            "Line one\nLine two."
        )
    }

    func testLiteralNewLineMentionIsNotReplaced() {
        let literal = "Make sure you add a new line at the end of the file."
        XCTAssertEqual(DictationCommandProcessor.apply(to: literal), literal)

        let literal2 = "Look at the next line in the log."
        XCTAssertEqual(DictationCommandProcessor.apply(to: literal2), literal2)
    }

    // MARK: - FormattingContext

    func testFormattingContextInference() {
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.apple.mail"), .email)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.superhuman.electron"), .email)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.apple.MobileSMS"), .chat)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.tinyspeck.slackmacgap"), .chat)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.apple.dt.Xcode"), .code)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.todesktop.230313mzl4w4u92"), .code)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: "com.apple.Safari"), .general)
        XCTAssertEqual(FormattingContext.infer(bundleIdentifier: nil), .general)

        // Browser webmail & webchat detection via window title
        XCTAssertEqual(
            FormattingContext.infer(
                bundleIdentifier: "com.google.Chrome",
                windowTitle: "Inbox (3) - caden@altora.ai - Gmail"
            ),
            .email
        )
        XCTAssertEqual(
            FormattingContext.infer(
                bundleIdentifier: "company.thebrowser.Browser",
                windowTitle: "Mail - Caden Li - Outlook"
            ),
            .email
        )
        XCTAssertEqual(
            FormattingContext.infer(
                bundleIdentifier: "com.apple.Safari",
                windowTitle: "general - Altora - Slack"
            ),
            .chat
        )
    }

    // MARK: - SmartFormattingGuardrails

    func testFastPathSkipsTrivialUtterancesButNotEmojiCues() {
        XCTAssertTrue(SmartFormattingGuardrails.shouldSkipLLM(for: "Yes."))
        XCTAssertTrue(SmartFormattingGuardrails.shouldSkipLLM(for: "Sounds good"))
        XCTAssertFalse(SmartFormattingGuardrails.shouldSkipLLM(for: "Smiley face."))
        XCTAssertFalse(SmartFormattingGuardrails.shouldSkipLLM(for: "Fire emoji"))
        XCTAssertFalse(SmartFormattingGuardrails.shouldSkipLLM(for: "Hi Sarah, let's meet at three tomorrow."))
    }

    func testWrapperArtifactStripping() {
        XCTAssertEqual(
            SmartFormattingGuardrails.stripWrapperArtifacts(
                output: "<transcript>\nSounds good 😊\n</transcript>",
                originalInput: "sounds good smiley face"
            ),
            "Sounds good 😊"
        )
        XCTAssertEqual(
            SmartFormattingGuardrails.stripWrapperArtifacts(
                output: "\"Sounds good 😊\"",
                originalInput: "sounds good smiley face"
            ),
            "Sounds good 😊"
        )
        // Preserve intentional quotes when the original input was already quoted.
        XCTAssertEqual(
            SmartFormattingGuardrails.stripWrapperArtifacts(
                output: "\"Hello world\"",
                originalInput: "\"hello world\""
            ),
            "\"Hello world\""
        )
    }

    func testEditPlausibilityGuardrails() {
        // Normal formatted email / edit passes.
        XCTAssertTrue(SmartFormattingGuardrails.isPlausibleEdit(
            input: "hi sarah thanks for sending the deck over let's chat tomorrow best caden",
            output: "Hi Sarah,\n\nThanks for sending the deck over. Let's chat tomorrow.\n\nBest,\nCaden"
        ))

        // Rejects assistant refusal / meta-chatter.
        XCTAssertFalse(SmartFormattingGuardrails.isPlausibleEdit(
            input: "what's the difference between let and var in swift",
            output: "Sure, here is the edited transcript: What's the difference between let and var in Swift?"
        ))
        XCTAssertFalse(SmartFormattingGuardrails.isPlausibleEdit(
            input: "what's the difference between let and var in swift",
            output: "In Swift, `let` declares an immutable constant whose value cannot be reassigned after initialization, whereas `var` declares a mutable variable that you can modify later in your code."
        ))

        // Rejects truncated output on longer transcripts.
        XCTAssertFalse(SmartFormattingGuardrails.isPlausibleEdit(
            input: "one two three four five six seven eight nine ten eleven twelve thirteen fourteen",
            output: "One two three."
        ))

        // Regression: rejects regurgitated prompt / unrelated hallucination on short input.
        XCTAssertFalse(SmartFormattingGuardrails.isPlausibleEdit(
            input: "How are you?",
            output: "Hi Sam,\n\nWhen are we meeting?\n\nThanks,\nAlex"
        ))
        XCTAssertTrue(SmartFormattingGuardrails.shouldSkipLLM(for: "How are you?"))
        XCTAssertTrue(SmartFormattingGuardrails.shouldSkipLLM(for: "What is it?"))
    }

    func testEmailLayoutProcessor() {
        XCTAssertEqual(
            EmailLayoutProcessor.apply(
                to: "Dear Jan, when are we gonna meet again? Can you send me a GCAL link? Thanks, Caden.",
                context: .email
            ),
            "Dear Jan,\n\nWhen are we gonna meet again? Can you send me a GCAL link?\n\nThanks,\nCaden"
        )
        XCTAssertEqual(
            EmailLayoutProcessor.apply(
                to: "Hi Alex, just following up on the contract. Best, Caden.",
                context: .general
            ),
            "Hi Alex,\n\nJust following up on the contract.\n\nBest,\nCaden"
        )
        // Casual short chat message should NOT become a multi-line email.
        XCTAssertEqual(
            EmailLayoutProcessor.apply(to: "Hey Sarah, how are you?", context: .chat),
            "Hey Sarah, how are you?"
        )
        XCTAssertEqual(
            EmailLayoutProcessor.apply(to: "How are you?", context: .email),
            "How are you?"
        )
    }

    func testUnambiguousCodingHomophones() {
        XCTAssertEqual(
            SmartFormattingGuardrails.fixUnambiguousCodingHomophones(in: "Run get pull and then get push to get hub."),
            "Run git pull and then git push to GitHub."
        )
        XCTAssertEqual(
            SmartFormattingGuardrails.fixUnambiguousCodingHomophones(in: "Do a get rebase and check get status."),
            "Do a git rebase and check git status."
        )
        // Ordinary English "get pulled" stays untouched outside LLM code context.
        let english = "Don't get pulled into that meeting."
        XCTAssertEqual(
            SmartFormattingGuardrails.fixUnambiguousCodingHomophones(in: english),
            english
        )
        XCTAssertFalse(SmartFormattingGuardrails.shouldSkipLLM(for: "Get pulled.", context: .code))
        XCTAssertFalse(SmartFormattingGuardrails.shouldSkipLLM(for: "Get pull.", context: .general))
    }
}
