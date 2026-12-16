import Foundation

/// High-level writing context inferred from the frontmost macOS application (and optional
/// focused window title for web apps like Gmail or Outlook Web) when dictation starts.
public enum FormattingContext: String, Codable, CaseIterable, Equatable, Sendable {
    case general
    case email
    case chat
    case code

    /// Maps a macOS application bundle identifier and optional focused window title
    /// (e.g. Chrome tab `"Inbox - Gmail"`) to a formatting context.
    public static func infer(
        bundleIdentifier: String?,
        windowTitle: String? = nil
    ) -> FormattingContext {
        let id = bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        if !id.isEmpty {
            if emailBundleIDs.contains(id) || emailSubstrings.contains(where: { id.contains($0) }) {
                return .email
            }

            if chatBundleIDs.contains(id) || chatSubstrings.contains(where: { id.contains($0) }) {
                return .chat
            }

            if codeBundleIDs.contains(id) || codeSubstrings.contains(where: { id.contains($0) }) {
                return .code
            }
        }

        // For browsers (Gmail, Outlook Web, Superhuman Web, Slack/Discord Web, etc.), inspect window title.
        if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !title.isEmpty,
           id.isEmpty || browserBundleIDs.contains(id) || browserSubstrings.contains(where: { id.contains($0) }) {
            if emailWindowTitleCues.contains(where: { title.contains($0) }) {
                return .email
            }
            if chatWindowTitleCues.contains(where: { title.contains($0) }) {
                return .chat
            }
        }

        return .general
    }

    private static let emailBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.superhuman.electron",
        "com.readdle.smartemail-macos",
        "com.readdle.sparkdesktop",
        "com.microsoft.outlook",
        "com.mimestream.mimestream",
        "org.mozilla.thunderbird",
        "it.bloop.airmail2",
        "com.edisonmail.edisonmail",
        "com.basecamp.hey.desktop",
        "io.canarymail.canarymaildesktop",
        "com.fastmail.mac",
        "com.postbox-inc.postbox",
        "com.freron.mailmate",
    ]

    private static let emailSubstrings: [String] = [
        "superhuman",
        "mimestream",
        "sparkdesktop",
        "canarymail",
        "thunderbird",
        "mailmate",
    ]

    private static let chatBundleIDs: Set<String> = [
        "com.apple.mobilesms",
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "com.hnc.discordptb",
        "com.hnc.discordcanary",
        "net.whatsapp.whatsapp",
        "desktop.whatsapp",
        "ru.keepcoder.telegram",
        "org.telegram.desktop",
        "org.whispersystems.signal-desktop",
        "com.facebook.archon",
        "com.facebook.archon.developerid",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tencent.xinwechat",
        "com.beeper.desktop",
        "com.texts.texts",
        "com.linear.linear",
    ]

    private static let chatSubstrings: [String] = [
        "slack",
        "discord",
        "whatsapp",
        "telegram",
        "signal-desktop",
        "beeper",
    ]

    private static let codeBundleIDs: Set<String> = [
        "com.apple.dt.xcode",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.zed",
        "com.sublimetext.4",
    ]

    private static let codeSubstrings: [String] = [
        "jetbrains",
        "xcode",
        "vscode",
        "iterm",
        "ghostty",
        "alacritty",
        "wezterm",
    ]

    private static let browserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.google.chrome.beta",
        "company.thebrowser.browser", // Arc
        "company.thebrowser.dia",     // Dia
        "com.brave.browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "app.zen-browser.zen",
        "com.kagi.kagimacos",         // Orion
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
    ]

    private static let browserSubstrings: [String] = [
        "safari",
        "chrome",
        "thebrowser",
        "brave",
        "firefox",
        "edgemac",
        "vivaldi",
        "zen-browser",
    ]

    private static let emailWindowTitleCues: [String] = [
        "gmail",
        "- mail -",
        "outlook",
        "superhuman",
        "fastmail",
        "proton mail",
        "protonmail",
        "yahoo mail",
        "icloud mail",
        "hey -",
        "inbox (",
        "sent mail -",
        "drafts -",
    ]

    private static let chatWindowTitleCues: [String] = [
        "slack",
        "discord",
        "whatsapp",
        "telegram",
        "messenger",
    ]
}
