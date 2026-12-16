import XCTest
import NanoFlowCore

final class AudioChunkerTests: XCTestCase {
    private func makeTone(
        sampleCount: Int,
        amplitude: Float = 0.25,
        frequency: Float = 440
    ) -> [Float] {
        let rate = Float(AudioChunker.sampleRate)
        return (0..<sampleCount).map { i in
            amplitude * sin(2 * .pi * frequency * Float(i) / rate)
        }
    }

    // MARK: - Chunking

    func testShortClipsBelowMinSamplesReturnEmpty() {
        XCTAssertTrue(AudioChunker.chunk([]).isEmpty)
        XCTAssertTrue(AudioChunker.chunk(Array(repeating: 0.2, count: AudioChunker.minSamples - 1)).isEmpty)
    }

    func testMinSamplesClipReturnsSingleChunk() {
        let clip = makeTone(sampleCount: AudioChunker.minSamples)
        let chunks = AudioChunker.chunk(clip)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, AudioChunker.minSamples)
    }

    func testExact35SecondClipReturnsSingleChunk() {
        let clip = makeTone(sampleCount: AudioChunker.maxWindowSamples)
        let chunks = AudioChunker.chunk(clip)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].count, AudioChunker.maxWindowSamples)
    }

    func test45SecondClipSplitsAtQuietPointBetween26And30Seconds() {
        let totalSamples = 45 * AudioChunker.sampleRate
        var clip = makeTone(sampleCount: totalSamples, amplitude: 0.3)

        // Carve a 100ms silent gap centered at 28.0s.
        let quietStart = 28 * AudioChunker.sampleRate - 800
        let quietEnd = 28 * AudioChunker.sampleRate + 800
        for i in quietStart..<quietEnd {
            clip[i] = 0
        }

        let chunks = AudioChunker.chunk(clip)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.count }, totalSamples)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= AudioChunker.maxWindowSamples })

        let firstSplit = chunks[0].count
        XCTAssertGreaterThanOrEqual(firstSplit, quietStart)
        XCTAssertLessThanOrEqual(firstSplit, quietEnd)
    }

    func test75SecondClipSplitsIntoThreeWindowsAtQuietPoints() {
        let totalSamples = 75 * AudioChunker.sampleRate
        var clip = makeTone(sampleCount: totalSamples, amplitude: 0.3)

        // Plant first silent gap around 27.5s.
        let firstGapStart = Int(27.5 * Double(AudioChunker.sampleRate)) - 800
        let firstGapEnd = Int(27.5 * Double(AudioChunker.sampleRate)) + 800
        for i in firstGapStart..<firstGapEnd {
            clip[i] = 0
        }

        // Plant second silent gap around 56.0s (~28.5s after first split).
        let secondGapStart = 56 * AudioChunker.sampleRate - 800
        let secondGapEnd = 56 * AudioChunker.sampleRate + 800
        for i in secondGapStart..<secondGapEnd {
            clip[i] = 0
        }

        let chunks = AudioChunker.chunk(clip)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.count }, totalSamples)
        XCTAssertTrue(chunks.allSatisfy { $0.count >= AudioChunker.minSamples && $0.count <= AudioChunker.maxWindowSamples })

        let split1 = chunks[0].count
        let split2 = split1 + chunks[1].count
        XCTAssertTrue((firstGapStart...firstGapEnd).contains(split1))
        XCTAssertTrue((secondGapStart...secondGapEnd).contains(split2))
    }

    func testNonFiniteSamplesAreSanitizedToZero() {
        var clip = Array(repeating: Float(0.1), count: AudioChunker.minSamples)
        clip[0] = .nan
        clip[1] = .infinity
        clip[2] = -.infinity

        let chunks = AudioChunker.chunk(clip)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0][0], 0)
        XCTAssertEqual(chunks[0][1], 0)
        XCTAssertEqual(chunks[0][2], 0)
        XCTAssertTrue(chunks[0].allSatisfy { $0.isFinite })
    }

    // MARK: - Silence Detection & RMS Normalization

    func testSilenceDetection() {
        XCTAssertTrue(AudioChunker.isEffectivelySilent([]))
        XCTAssertTrue(AudioChunker.isEffectivelySilent(Array(repeating: 0.5, count: AudioChunker.minSamples - 1)))
        XCTAssertTrue(AudioChunker.isEffectivelySilent(Array(repeating: 0.0, count: AudioChunker.sampleRate)))
        XCTAssertTrue(AudioChunker.isEffectivelySilent(Array(repeating: 0.001, count: AudioChunker.sampleRate)))
        XCTAssertTrue(AudioChunker.isEffectivelySilent(Array(repeating: Float.nan, count: AudioChunker.sampleRate)))

        let speech = makeTone(sampleCount: AudioChunker.sampleRate, amplitude: 0.05)
        XCTAssertFalse(AudioChunker.isEffectivelySilent(speech))
        XCTAssertTrue(AudioChunker.isEffectivelySilent(speech, rmsThreshold: 0.1))
    }

    func testNormalizedRMSRangeAndMonotonicity() {
        XCTAssertEqual(AudioChunker.normalizedRMS([]), 0)
        XCTAssertEqual(AudioChunker.normalizedRMS(Array(repeating: 0, count: 1000)), 0)

        let soft = makeTone(sampleCount: 1600, amplitude: 0.02)
        let normal = makeTone(sampleCount: 1600, amplitude: 0.10)
        let loud = makeTone(sampleCount: 1600, amplitude: 0.40)
        let fullScale = Array(repeating: Float(1.0), count: 1600)

        let softLevel = AudioChunker.normalizedRMS(soft)
        let normalLevel = AudioChunker.normalizedRMS(normal)
        let loudLevel = AudioChunker.normalizedRMS(loud)
        let maxLevel = AudioChunker.normalizedRMS(fullScale)

        XCTAssertGreaterThan(softLevel, 0.1)
        XCTAssertLessThan(softLevel, normalLevel)
        XCTAssertLessThan(normalLevel, loudLevel)
        XCTAssertLessThan(loudLevel, 0.9)
        XCTAssertEqual(maxLevel, 1.0, accuracy: 1e-5)

        // UnsafeBufferPointer overload matches array overload.
        let bufferLevel = normal.withUnsafeBufferPointer { AudioChunker.normalizedRMS($0) }
        XCTAssertEqual(bufferLevel, normalLevel)
    }

    // MARK: - TranscriptCleaner

    func testTranscriptCleanerJoinsAndCleansChunks() {
        XCTAssertEqual(TranscriptCleaner.joinAndClean([]), "")
        XCTAssertEqual(TranscriptCleaner.joinAndClean(["", "   ", "\t\n  "]), "")
        XCTAssertEqual(
            TranscriptCleaner.joinAndClean(["  Hello   \t  world  "]),
            "Hello world"
        )
        XCTAssertEqual(
            TranscriptCleaner.joinAndClean([
                "  First   window. ",
                "   ",
                "\tSecond  \t window!  ",
                "Third window."
            ]),
            "First window. Second window! Third window."
        )
        XCTAssertEqual(
            TranscriptCleaner.joinAndClean(["Line  one  \r\n  Line   two"]),
            "Line one\nLine two"
        )
    }

    // MARK: - AppSettings

    func testAppSettingsPersistenceRoundTrip() {
        let suiteName = "com.nanoflow.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(AppSettings.load(defaults: defaults), AppSettings())

        let custom = AppSettings(
            language: "ja",
            restoreClipboard: false,
            playFeedbackSounds: false,
            modelDirectoryPath: "/tmp/models"
        )
        custom.save(defaults: defaults)

        XCTAssertEqual(AppSettings.load(defaults: defaults), custom)
        XCTAssertEqual(AppSettings.supportedLanguages.count, 14)
    }
}
