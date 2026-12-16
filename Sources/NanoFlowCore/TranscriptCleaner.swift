import Foundation

public enum TranscriptCleaner {
    /// Trims whitespace, collapses repeated horizontal whitespace, and joins multi-window transcript chunks cleanly.
    public static func joinAndClean(_ chunks: [String]) -> String {
        let cleaned = chunks
            .map(cleanChunk)
            .filter { !$0.isEmpty }

        return cleaned.joined(separator: " ")
    }

    private static func cleanChunk(_ raw: String) -> String {
        let normalizedNewlines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalizedNewlines.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var result = String()
        result.reserveCapacity(trimmed.count)
        var previousWasHorizontalSpace = false

        for scalar in trimmed.unicodeScalars {
            if scalar == "\n" {
                if previousWasHorizontalSpace, result.last == " " {
                    result.removeLast()
                }
                previousWasHorizontalSpace = false
                result.append("\n")
            } else if CharacterSet.whitespaces.contains(scalar) {
                if !previousWasHorizontalSpace && result.last != "\n" {
                    result.append(" ")
                    previousWasHorizontalSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                previousWasHorizontalSpace = false
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
