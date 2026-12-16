import Foundation

public enum AudioChunker {
    public static let sampleRate: Int = 16_000
    public static let minSamples: Int = 320            // 20 ms
    public static let maxWindowSamples: Int = 560_000  // 35 s
    public static let searchStartSamples: Int = 26 * 16_000
    public static let searchEndSamples: Int = 30 * 16_000

    private static let quietWindowSamples: Int = 800   // 50 ms at 16 kHz

    /// Splits arbitrary-length 16 kHz mono Float samples into <= 35s windows at quiet 50ms points (between 26s and 30s).
    /// Drops any trailing slice shorter than minSamples (or returns [] if input < minSamples).
    /// Sanitizes non-finite samples to 0.
    public static func chunk(_ samples: [Float]) -> [[Float]] {
        guard samples.count >= minSamples else { return [] }

        let sanitized = samples.map { $0.isFinite ? $0 : Float(0) }

        if sanitized.count <= maxWindowSamples {
            return [sanitized]
        }

        var chunks: [[Float]] = []
        var start = 0

        while start < sanitized.count {
            let remaining = sanitized.count - start
            if remaining < minSamples {
                break
            }
            if remaining <= maxWindowSamples {
                chunks.append(Array(sanitized[start..<sanitized.count]))
                break
            }

            let searchStart = start + searchStartSamples
            let searchEnd = min(start + searchEndSamples, sanitized.count)
            let splitIndex = findQuietestSplitIndex(
                in: sanitized,
                searchStart: searchStart,
                searchEnd: searchEnd
            )

            chunks.append(Array(sanitized[start..<splitIndex]))
            start = splitIndex
        }

        return chunks
    }

    /// Computes normalized RMS level in 0...1 (with gentle perceptual scaling so speech moves smoothly 0.1..0.9).
    public static func normalizedRMS(_ samples: UnsafeBufferPointer<Float>) -> Float {
        let rms = rawRMS(samples)
        guard rms > 0 else { return 0 }
        let clamped = min(Double(rms), 1.0)
        let scaled = pow(clamped, 0.38)
        return Float(min(max(scaled, 0.0), 1.0))
    }

    public static func normalizedRMS(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { normalizedRMS($0) }
    }

    /// Returns true if the audio is shorter than minSamples or RMS is below rmsThreshold.
    public static func isEffectivelySilent(_ samples: [Float], rmsThreshold: Float = 0.002) -> Bool {
        guard samples.count >= minSamples else { return true }
        let rms = samples.withUnsafeBufferPointer { rawRMS($0) }
        return rms < rmsThreshold
    }

    // MARK: - Private Helpers

    private static func rawRMS(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }

        var sumSquares: Double = 0
        for sample in samples {
            if sample.isFinite {
                let value = Double(sample)
                sumSquares += value * value
            }
        }

        let meanSquare = sumSquares / Double(samples.count)
        return Float(sqrt(meanSquare))
    }

    private static func findQuietestSplitIndex(
        in samples: [Float],
        searchStart: Int,
        searchEnd: Int
    ) -> Int {
        let spanCount = searchEnd - searchStart
        guard spanCount >= quietWindowSamples else {
            return searchStart + spanCount / 2
        }

        // Prefix sum of squared amplitudes across the search region for exact O(N) window energy queries.
        var prefixSquares = [Double](repeating: 0, count: spanCount + 1)
        for i in 0..<spanCount {
            let value = Double(samples[searchStart + i])
            prefixSquares[i + 1] = prefixSquares[i] + (value * value)
        }

        let lastWindowOffset = spanCount - quietWindowSamples
        var bestOffset = 0
        var bestEnergy = Double.greatestFiniteMagnitude

        for offset in 0...lastWindowOffset {
            let energy = prefixSquares[offset + quietWindowSamples] - prefixSquares[offset]
            if energy < bestEnergy {
                bestEnergy = energy
                bestOffset = offset
            }
        }

        return searchStart + bestOffset + (quietWindowSamples / 2)
    }
}
