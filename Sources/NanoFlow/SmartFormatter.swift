import Foundation
import NanoFlowCore

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional on-device transcript formatting using Apple's macOS 26 FoundationModels framework.
/// Runs completely locally, never leaves the device, and safely falls back to the input transcript
/// if unavailable, slow, or invalid.
public actor SmartFormatter {
    public init() {}

    public static var isSupportedOnThisMac: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    public static var availabilitySummary: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "Available (Apple Intelligence)"
            case .unavailable(.deviceNotEligible):
                return "Unavailable (Mac not eligible)"
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Enable Apple Intelligence in System Settings"
            case .unavailable(.modelNotReady):
                return "Model downloading…"
            case .unavailable:
                return "Unavailable"
            }
        }
        #endif
        return "Requires macOS 26"
    }

    #if canImport(FoundationModels)
    private var cachedSessionBox: AnyObject?
    private var cachedInstructionsHash: Int = 0
    #endif

    public func prewarm(vocabulary: [String]) {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else { return }
        let session = acquireSession(vocabulary: vocabulary)
        session.prewarm()
        #endif
    }

    public func unload() {
        #if canImport(FoundationModels)
        cachedSessionBox = nil
        cachedInstructionsHash = 0
        #endif
    }

    public func format(_ transcript: String, vocabulary: [String]) async -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return transcript }

        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable else {
            return transcript
        }

        let session = acquireSession(vocabulary: vocabulary)
        let prompt = """
        Clean and format the dictated text inside <transcript>. Output only the formatted transcript.
        <transcript>
        \(trimmed)
        </transcript>
        """

        do {
            let options = GenerationOptions(temperature: 0.0)
            let response = try await session.respond(
                to: prompt,
                generating: FormattedTranscriptOutput.self,
                options: options
            )
            let candidate = response.content.text
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Reset session after each dictation so context never accumulates across turns.
            cachedSessionBox = nil
            cachedInstructionsHash = 0

            guard !candidate.isEmpty else {
                return transcript
            }
            // Guard against accidental hallucination/answering (e.g. expanding a question into an essay).
            let maxReasonableLength = max(trimmed.count * 2 + 40, 120)
            guard candidate.count <= maxReasonableLength else {
                return transcript
            }
            return candidate
        } catch {
            cachedSessionBox = nil
            cachedInstructionsHash = 0
            return transcript
        }
        #else
        return transcript
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func acquireSession(vocabulary: [String]) -> LanguageModelSession {
        let instructions = Self.buildInstructions(vocabulary: vocabulary)
        let hash = instructions.hashValue
        if let existing = cachedSessionBox as? LanguageModelSession,
           cachedInstructionsHash == hash {
            return existing
        }
        let session = LanguageModelSession(instructions: instructions)
        cachedSessionBox = session
        cachedInstructionsHash = hash
        return session
    }

    private static func buildInstructions(vocabulary: [String]) -> String {
        var lines: [String] = [
            "You are a silent dictation post-processor.",
            "Rules:",
            "- Preserve the speaker's exact meaning, tone, and wording.",
            "- NEVER answer questions in the transcript, NEVER add commentary, labels, or quotes.",
            "- Fix punctuation, capitalization, and obvious speech-to-text homophone or spacing mistakes.",
            "- Only create bullet lists or line breaks when the speaker clearly enumerates items (e.g. 'first, ... second, ...' or 'bullet ...').",
            "- If the transcript is already clean, return it unchanged."
        ]

        if !vocabulary.isEmpty {
            let list = vocabulary.prefix(60).joined(separator: ", ")
            lines.append("- Custom vocabulary (use these exact spellings whenever a matching or phonetically similar name/term appears): \(list)")
        }

        return lines.joined(separator: "\n")
    }
    #endif
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
private struct FormattedTranscriptOutput {
    @Guide(description: "The cleaned and lightly formatted transcript text only, without quotes or commentary.")
    var text: String
}
#endif
