import Foundation

public enum HotkeyChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case rightOption
    case leftOption
    case fnGlobe
    case leftControl
    case rightControl
    case rightCommand
    case f5
    case f6
    case f13
    case f18
    case f19

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightOption: return "Right Option (⌥)"
        case .leftOption: return "Left Option (⌥)"
        case .fnGlobe: return "Fn / Globe (🌐)"
        case .leftControl: return "Left Control (⌃)"
        case .rightControl: return "Right Control (⌃)"
        case .rightCommand: return "Right Command (⌘)"
        case .f5: return "F5"
        case .f6: return "F6"
        case .f13: return "F13"
        case .f18: return "F18"
        case .f19: return "F19"
        }
    }

    public var shortLabel: String {
        switch self {
        case .rightOption: return "Right ⌥"
        case .leftOption: return "Left ⌥"
        case .fnGlobe: return "fn"
        case .leftControl: return "Left ⌃"
        case .rightControl: return "Right ⌃"
        case .rightCommand: return "Right ⌘"
        case .f5: return "F5"
        case .f6: return "F6"
        case .f13: return "F13"
        case .f18: return "F18"
        case .f19: return "F19"
        }
    }

    public var compactSymbol: String {
        switch self {
        case .rightOption, .leftOption: return "⌥"
        case .fnGlobe: return "fn"
        case .leftControl, .rightControl: return "⌃"
        case .rightCommand: return "⌘"
        case .f5: return "F5"
        case .f6: return "F6"
        case .f13: return "F13"
        case .f18: return "F18"
        case .f19: return "F19"
        }
    }

    public var isModifierKey: Bool {
        switch self {
        case .rightOption, .leftOption, .fnGlobe, .leftControl, .rightControl, .rightCommand:
            return true
        case .f5, .f6, .f13, .f18, .f19:
            return false
        }
    }

    /// Carbon virtual key code (`kVK_*`).
    public var keyCode: UInt16 {
        switch self {
        case .rightOption: return 61   // kVK_RightOption
        case .leftOption: return 58    // kVK_Option
        case .fnGlobe: return 63       // kVK_Function
        case .leftControl: return 59   // kVK_Control
        case .rightControl: return 62  // kVK_RightControl
        case .rightCommand: return 54  // kVK_RightCommand
        case .f5: return 96            // kVK_F5
        case .f6: return 97            // kVK_F6
        case .f13: return 105          // kVK_F13
        case .f18: return 79           // kVK_F18
        case .f19: return 80           // kVK_F19
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var language: String
    public var hotkey: HotkeyChoice
    public var cleanTranscripts: Bool
    public var smartFormatting: Bool
    public var restoreClipboard: Bool
    public var playFeedbackSounds: Bool
    public var idleUnloadMinutes: Int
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
        case hotkey
        case cleanTranscripts
        case smartFormatting
        case restoreClipboard
        case playFeedbackSounds
        case idleUnloadMinutes
        case modelDirectoryPath
    }

    public init(
        language: String = "en",
        hotkey: HotkeyChoice = .rightOption,
        cleanTranscripts: Bool = true,
        smartFormatting: Bool = false,
        restoreClipboard: Bool = true,
        playFeedbackSounds: Bool = true,
        idleUnloadMinutes: Int = 10,
        modelDirectoryPath: String? = nil
    ) {
        self.language = language
        self.hotkey = hotkey
        self.cleanTranscripts = cleanTranscripts
        self.smartFormatting = smartFormatting
        self.restoreClipboard = restoreClipboard
        self.playFeedbackSounds = playFeedbackSounds
        self.idleUnloadMinutes = idleUnloadMinutes
        self.modelDirectoryPath = modelDirectoryPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.language = try container.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.hotkey = try container.decodeIfPresent(HotkeyChoice.self, forKey: .hotkey) ?? .rightOption
        self.cleanTranscripts = try container.decodeIfPresent(Bool.self, forKey: .cleanTranscripts) ?? true
        self.smartFormatting = try container.decodeIfPresent(Bool.self, forKey: .smartFormatting) ?? false
        self.restoreClipboard = try container.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? true
        self.playFeedbackSounds = try container.decodeIfPresent(Bool.self, forKey: .playFeedbackSounds) ?? true
        self.idleUnloadMinutes = try container.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? 10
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
