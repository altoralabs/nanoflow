import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var language: String
    public var cleanTranscripts: Bool
    public var restoreClipboard: Bool
    public var playFeedbackSounds: Bool
    public var modelDirectoryPath: String?

    public static let supportedLanguages: [(code: String, name: String)] = [
        ("en", "English"), ("fr", "French"), ("de", "German"), ("it", "Italian"),
        ("es", "Spanish"), ("pt", "Portuguese"), ("el", "Greek"), ("nl", "Dutch"),
        ("pl", "Polish"), ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"),
        ("vi", "Vietnamese"), ("ar", "Arabic")
    ]

    private static let storageKey = "com.nanoflow.appSettings"

    private enum CodingKeys: String, CodingKey {
        case language
        case cleanTranscripts
        case restoreClipboard
        case playFeedbackSounds
        case modelDirectoryPath
    }

    public init(
        language: String = "en",
        cleanTranscripts: Bool = true,
        restoreClipboard: Bool = true,
        playFeedbackSounds: Bool = true,
        modelDirectoryPath: String? = nil
    ) {
        self.language = language
        self.cleanTranscripts = cleanTranscripts
        self.restoreClipboard = restoreClipboard
        self.playFeedbackSounds = playFeedbackSounds
        self.modelDirectoryPath = modelDirectoryPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.language = try container.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.cleanTranscripts = try container.decodeIfPresent(Bool.self, forKey: .cleanTranscripts) ?? true
        self.restoreClipboard = try container.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? true
        self.playFeedbackSounds = try container.decodeIfPresent(Bool.self, forKey: .playFeedbackSounds) ?? true
        self.modelDirectoryPath = try container.decodeIfPresent(String.self, forKey: .modelDirectoryPath)
    }

    public static func load(defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    public func save(defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
