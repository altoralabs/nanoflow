import Foundation
import XCTest
@testable import NanoFlowCore

final class VocabularyTests: XCTestCase {
    func testExplicitAliasHotSwapAndLongestMatch() {
        let entries = [
            VocabularyEntry(term: "caden@altora.ai", aliases: ["my email", "work email"], autoMatchSimilar: false),
            VocabularyEntry(term: "Wispr Flow", aliases: ["whisper flow", "wispr"]),
        ]

        let input = "Send it to my email and compare with whisper flow."
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, "Send it to caden@altora.ai and compare with Wispr Flow.")
    }

    func testCamelCaseAndCompoundNormalization() {
        let entries = [
            VocabularyEntry(term: "NanoFlow"),
            VocabularyEntry(term: "LiveKit"),
            VocabularyEntry(term: "Core ML"),
        ]

        let input = "We built nano flow with core ml and live-kit today."
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, "We built NanoFlow with Core ML and LiveKit today.")
    }

    func testPhoneticProperNounMatching() {
        let entries = [
            VocabularyEntry(term: "Caden"),
            VocabularyEntry(term: "Altora"),
            VocabularyEntry(term: "Sonora"),
            VocabularyEntry(term: "Supabase"),
        ]

        let input = "Hey Kaden and Kayden, let's deploy Sanora for El Tora on Superbase."
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, "Hey Caden and Caden, let's deploy Sonora for Altora on Supabase.")
    }

    func testPreservesPunctuationAndPossessives() {
        let entries = [
            VocabularyEntry(term: "Caden"),
            VocabularyEntry(term: "Altora"),
        ]

        let input = "Isn't Kaden's demo at (Altorra), right?"
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, "Isn't Caden's demo at (Altora), right?")
    }

    func testDoesNotCorruptCommonEnglishWords() {
        let entries = [
            VocabularyEntry(term: "Altora"),
            VocabularyEntry(term: "Caden"),
        ]

        let input = "We should alter our ultra fast plan at our office, not later."
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, input)
    }

    func testRespectsDisabledAndAutoMatchFlags() {
        let entries = [
            VocabularyEntry(term: "Altora", autoMatchSimilar: false, isEnabled: true),
            VocabularyEntry(term: "Caden", autoMatchSimilar: true, isEnabled: false),
        ]

        // "Altorra" should not match when autoMatchSimilar is false; exact "altora" still normalizes casing.
        // "Kaden" should not match when entry is disabled.
        let input = "Hey Kaden, altora vs Altorra."
        let result = VocabularyProcessor.apply(to: input, entries: entries)
        XCTAssertEqual(result, "Hey Kaden, Altora vs Altorra.")
    }

    func testStoreRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nanoflow-vocab-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("vocabulary.json")
        let entries = [
            VocabularyEntry(term: "Altora", aliases: ["al tora", "el tora"], autoMatchSimilar: true),
            VocabularyEntry(term: "Caden Li", aliases: ["kaden lee"], autoMatchSimilar: true),
        ]

        try VocabularyStore.save(entries, to: fileURL)
        let loaded = VocabularyStore.load(from: fileURL)
        XCTAssertEqual(loaded, entries)
    }

    func testTranscriptHistoryStoreRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nanoflow-history-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("history.json")
        let timestamp = Date(timeIntervalSince1970: 1_765_843_200)
        let records = [
            TranscriptRecord(text: "Hello Altora and Jaiyen.", createdAt: timestamp, durationSeconds: 3.4, language: "en"),
            TranscriptRecord(text: "Second transcript", createdAt: timestamp.addingTimeInterval(-60), durationSeconds: 1.8, language: "en"),
        ]

        try TranscriptHistoryStore.save(records, to: fileURL)
        let loaded = TranscriptHistoryStore.load(from: fileURL)
        XCTAssertEqual(loaded, records)
        XCTAssertEqual(loaded.first?.wordCount, 4)
    }

    func testHotkeyChoiceSettingsRoundTrip() throws {
        var settings = AppSettings()
        XCTAssertEqual(settings.hotkey, .rightOption)
        settings.hotkey = .f5
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        XCTAssertEqual(decoded.hotkey, .f5)
        XCTAssertFalse(HotkeyChoice.f5.isModifierKey)
        XCTAssertTrue(HotkeyChoice.leftControl.isModifierKey)
        XCTAssertTrue(HotkeyChoice.fnGlobe.isModifierKey)
    }
}
