import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import NanoFlowCore
import os

@main
enum NanoFlowMain {
    @MainActor
    static func main() {
        if let testFormatOptions = TestFormatOptions.parse(arguments: CommandLine.arguments) {
            let exitCode = TestFormatRunner.runSync(options: testFormatOptions)
            Foundation.exit(exitCode)
        }

        if let testOptions = TestWAVOptions.parse(arguments: CommandLine.arguments) {
            let exitCode = TestWAVRunner.runSync(options: testOptions)
            Foundation.exit(exitCode)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let delegate = AppDelegate()
        app.delegate = delegate

        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum ModelState: Equatable {
        case missing
        case loading
        case ready(modelRoot: URL, language: String)
        case unloadedIdle(modelRoot: URL, language: String)
        case failed(String)
    }

    private enum DictationState: Equatable {
        case idle
        case recording(locked: Bool)
        case transcribing
    }

    private var settings: AppSettings = AppSettings.load()
    private lazy var settingsBridge = SettingsBridge(settings: settings)
    private lazy var hotkeyMonitor = HotkeyMonitor(hotkey: settings.hotkey)
    private let audioRecorder = AudioRecorder()
    private let transcriptionService = TranscriptionService()
    private let smartFormatter = SmartFormatter()
    private let textInjector = TextInjector()
    private let overlayHUD = OverlayHUD()
    private let vocabularyManager = VocabularyManager()
    private let historyManager = TranscriptHistoryManager()
    private lazy var windowController = NanoFlowWindowController(
        vocabularyManager: vocabularyManager,
        historyManager: historyManager,
        settingsBridge: settingsBridge
    )

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()

    private var modelState: ModelState = .loading
    private var dictationState: DictationState = .idle

    private var warmUpTask: Task<Void, Never>?
    private var warmUpGeneration: UInt64 = 0
    private var accessibilityPollTask: Task<Void, Never>?
    private var smartFormatterWarmLoopTask: Task<Void, Never>?
    private var activeFormattingContext: FormattingContext = .general

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        overlayHUD.setHotkeySymbol(settings.hotkey.compactSymbol)

        audioRecorder.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in
                self?.overlayHUD.updateLevel(level)
            }
        }

        hotkeyMonitor.onWakeIntent = { [weak self] in
            self?.handleWakeIntent()
        }

        hotkeyMonitor.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        vocabularyManager.onEntriesChanged = { [weak self] _ in
            self?.refreshStatusItem()
        }

        historyManager.onRecordsChanged = { [weak self] _ in
            self?.refreshStatusItem()
        }

        settingsBridge.onUpdate = { [weak self] updated in
            self?.applySettings(updated)
        }

        configureIdleUnload()
        setupMainMenu()
        setupStatusItem()
        startHotkeyMonitorOrPollPermissions()
        startModelWarmUp(forceReload: false)
    }

    /// Installs a standard hidden main menu so keyboard shortcuts (⌘V, ⌘C, ⌘X, ⌘A, ⌘Z, ⌘W)
    /// and NanoFlow's own paste injection work inside NanoFlow's windows.
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "NanoFlow")
        appMenu.addItem(withTitle: "Quit NanoFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityPollTask?.cancel()
        accessibilityPollTask = nil
        stopSmartFormatterKeepWarmLoop()
        warmUpTask?.cancel()
        warmUpTask = nil
        hotkeyMonitor.stop()
        audioRecorder.cancel()
        transcriptionService.unload()
        let formatter = smartFormatter
        Task { await formatter.unload() }
    }

    // MARK: - Settings Sync

    private func applySettings(_ next: AppSettings) {
        let previous = settings
        settings = next
        settings.save()
        if settingsBridge.settings != next {
            settingsBridge.settings = next
        }

        if next.hotkey != previous.hotkey {
            hotkeyMonitor.hotkey = next.hotkey
            overlayHUD.setHotkeySymbol(next.hotkey.compactSymbol)
        }

        if next.idleUnloadMinutes != previous.idleUnloadMinutes {
            configureIdleUnload()
            if next.idleUnloadMinutes == 0, case .unloadedIdle = modelState {
                startModelWarmUp(forceReload: false)
            }
        }

        if !next.smartFormatting && previous.smartFormatting {
            stopSmartFormatterKeepWarmLoop()
            let formatter = smartFormatter
            Task { await formatter.unload() }
        }

        if next.language != previous.language || next.cleanTranscripts != previous.cleanTranscripts {
            startModelWarmUp(forceReload: false)
        } else {
            refreshStatusItem()
        }
    }

    // MARK: - Idle Unload & Wake Pre-Warm

    private func configureIdleUnload() {
        let minutes = max(0, settings.idleUnloadMinutes)
        transcriptionService.setIdleUnload(interval: TimeInterval(minutes * 60)) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .ready(let root, let lang) = self.modelState, self.dictationState == .idle {
                    self.modelState = .unloadedIdle(modelRoot: root, language: lang)
                    self.refreshStatusItem()
                }
                await self.smartFormatter.unload()
            }
        }
    }

    private func handleWakeIntent() {
        // Prevent the idle timer from evicting the model while the user is about to speak.
        transcriptionService.cancelPendingIdleUnload()

        // Immediately start reloading Core ML on hotkey press if it unloaded while idle.
        ensureModelWarming()

        // Prewarm Apple on-device Smart Formatting session for the active app while the user speaks.
        if settings.smartFormatting && SmartFormatter.isSupportedOnThisMac {
            let context = currentFormattingContext()
            let vocabHints = VocabularyProcessor.promptHintList(from: vocabularyManager.entries)
            let formatter = smartFormatter
            Task {
                await formatter.prewarm(context: context, vocabulary: vocabHints)
            }
        }
    }

    private func currentFormattingContext() -> FormattingContext {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            return .general
        }
        let windowTitle = Self.focusedWindowTitle(for: frontmost.processIdentifier)
        return FormattingContext.infer(
            bundleIdentifier: frontmost.bundleIdentifier,
            windowTitle: windowTitle
        )
    }

    private static func focusedWindowTitle(for pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        var focusedWindowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindowRef
        ) == .success, let focusedWindowRef else {
            return nil
        }
        let windowElement = focusedWindowRef as! AXUIElement
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            windowElement,
            kAXTitleAttribute as CFString,
            &titleRef
        ) == .success else {
            return nil
        }
        return titleRef as? String
    }

    /// Keeps Apple's on-device model loaded while the user speaks.
    /// macOS's `modelmanagerd` unloads the system model after ~6 seconds of inactivity,
    /// so refreshing `prewarm()` every 4.5 s during active recording prevents cold-start
    /// latency on longer or locked dictations while using zero resources when idle.
    private func startSmartFormatterKeepWarmLoop(context: FormattingContext) {
        stopSmartFormatterKeepWarmLoop()
        guard settings.smartFormatting && SmartFormatter.isSupportedOnThisMac else { return }

        let vocabHints = VocabularyProcessor.promptHintList(from: vocabularyManager.entries)
        let formatter = smartFormatter
        smartFormatterWarmLoopTask = Task {
            await formatter.prewarm(context: context, vocabulary: vocabHints)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(4500))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await formatter.prewarm(context: context, vocabulary: vocabHints, force: true)
            }
        }
    }

    private func stopSmartFormatterKeepWarmLoop() {
        smartFormatterWarmLoopTask?.cancel()
        smartFormatterWarmLoopTask = nil
    }

    private func ensureModelWarming() {
        switch modelState {
        case .unloadedIdle, .failed:
            startModelWarmUp(forceReload: false)
        case .missing, .loading, .ready:
            break
        }
    }

    // MARK: - Status Item & Menu

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        statusMenu.autoenablesItems = false
        item.menu = statusMenu
        statusItem = item

        refreshStatusItem()
    }

    func menuWillOpen(_ menu: NSMenu) {
        // Re-check Accessibility in case the user granted it manually while the app was running.
        if !hotkeyMonitor.isRunning, HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
            if hotkeyMonitor.start() {
                stopAccessibilityPolling()
            }
        }
        rebuildMenu()
        updateStatusIcon()
    }

    private func refreshStatusItem() {
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }

        let symbolName: String
        switch dictationState {
        case .recording:
            symbolName = "mic.fill"
        case .transcribing:
            symbolName = "ellipsis.circle"
        case .idle:
            if needsAttention {
                symbolName = "exclamationmark.triangle"
            } else {
                symbolName = "waveform"
            }
        }

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "NanoFlow")
        image?.isTemplate = true
        button.image = image
        button.toolTip = statusHeaderTitle()
    }

    private var needsAttention: Bool {
        if !HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
            return true
        }
        if AudioRecorder.authorizationStatus() != .authorized {
            return true
        }
        switch modelState {
        case .missing, .failed:
            return true
        case .loading, .ready, .unloadedIdle:
            return false
        }
    }

    private func statusHeaderTitle() -> String {
        let keyLabel = settings.hotkey.shortLabel
        switch dictationState {
        case .recording(let locked):
            return locked ? "Recording (Locked) · Tap \(keyLabel)" : "Recording · Release \(keyLabel)"
        case .transcribing:
            return "Transcribing…"
        case .idle:
            break
        }

        if !HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
            return "Accessibility needed"
        }

        if AudioRecorder.authorizationStatus() != .authorized {
            return "Microphone access needed"
        }

        switch modelState {
        case .missing:
            return "Model missing"
        case .loading:
            return "Loading Nano model…"
        case .failed:
            return "Model failed to load"
        case .ready:
            return "Ready · Hold or 2× \(keyLabel)"
        case .unloadedIdle:
            return "Ready (Idle Sleep) · Hold or 2× \(keyLabel)"
        }
    }

    private func rebuildMenu() {
        statusMenu.removeAllItems()

        // Status header
        let headerItem = NSMenuItem(title: statusHeaderTitle(), action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        statusMenu.addItem(headerItem)

        // Last transcript preview (click to copy again)
        if let transcript = historyManager.latestTranscript, !transcript.isEmpty {
            let preview = Self.truncatedPreview(transcript, maxLength: 42)
            let copyItem = NSMenuItem(
                title: "Copy: “\(preview)”",
                action: #selector(copyLastTranscript(_:)),
                keyEquivalent: ""
            )
            copyItem.target = self
            copyItem.toolTip = "Click to copy the last transcript again"
            statusMenu.addItem(copyItem)
        }

        statusMenu.addItem(.separator())

        // Transcript History window tab
        let historyCount = historyManager.records.count
        let historyTitle = historyCount > 0
            ? "Transcript History (\(historyCount))…"
            : "Transcript History…"
        let historyItem = NSMenuItem(
            title: historyTitle,
            action: #selector(openHistoryWindow(_:)),
            keyEquivalent: "h"
        )
        historyItem.target = self
        statusMenu.addItem(historyItem)

        // Vocabulary & Dictionary window tab
        let enabledVocabCount = vocabularyManager.entries.filter(\.isEnabled).count
        let vocabTitle = enabledVocabCount > 0
            ? "Vocabulary & Dictionary (\(enabledVocabCount))…"
            : "Vocabulary & Dictionary…"
        let vocabItem = NSMenuItem(
            title: vocabTitle,
            action: #selector(openVocabularyWindow(_:)),
            keyEquivalent: ","
        )
        vocabItem.target = self
        statusMenu.addItem(vocabItem)

        statusMenu.addItem(.separator())

        // Hotkey submenu
        let hotkeyItem = NSMenuItem(title: "Hotkey (\(settings.hotkey.shortLabel))", action: nil, keyEquivalent: "")
        let hotkeySubmenu = NSMenu(title: "Hotkey")
        hotkeySubmenu.autoenablesItems = false
        for choice in HotkeyChoice.allCases {
            let item = NSMenuItem(
                title: choice.displayName,
                action: #selector(selectHotkey(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = choice.rawValue
            item.state = (settings.hotkey == choice) ? .on : .off
            hotkeySubmenu.addItem(item)
        }
        hotkeyItem.submenu = hotkeySubmenu
        statusMenu.addItem(hotkeyItem)

        // Language submenu
        let languageItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        let languageSubmenu = NSMenu(title: "Language")
        languageSubmenu.autoenablesItems = false
        for entry in AppSettings.supportedLanguages {
            let item = NSMenuItem(
                title: "\(entry.name) (\(entry.code))",
                action: #selector(selectLanguage(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = entry.code
            item.state = (settings.language == entry.code) ? .on : .off
            languageSubmenu.addItem(item)
        }
        languageItem.submenu = languageSubmenu
        statusMenu.addItem(languageItem)

        statusMenu.addItem(.separator())

        // Clean transcripts toggle (uses Cohere Transcribe 2 Nano's native clean prompt token)
        let cleanItem = NSMenuItem(
            title: "Clean Transcripts (Remove Fillers)",
            action: #selector(toggleCleanTranscripts(_:)),
            keyEquivalent: ""
        )
        cleanItem.target = self
        cleanItem.state = settings.cleanTranscripts ? .on : .off
        statusMenu.addItem(cleanItem)

        // Optional Apple Intelligence on-device smart formatting
        let smartFormatSupported = SmartFormatter.isSupportedOnThisMac
        let smartFormatItem = NSMenuItem(
            title: "Smart Formatting (Apple Intelligence)",
            action: #selector(toggleSmartFormatting(_:)),
            keyEquivalent: ""
        )
        smartFormatItem.target = self
        smartFormatItem.isEnabled = smartFormatSupported
        smartFormatItem.state = (smartFormatSupported && settings.smartFormatting) ? .on : .off
        smartFormatItem.toolTip = smartFormatSupported
            ? "Formats punctuation, emails, bullet lists, spoken emojis, and custom vocabulary on-device using Apple Intelligence"
            : SmartFormatter.availabilitySummary
        statusMenu.addItem(smartFormatItem)

        // Auto-unload model after 10 minutes idle
        let idleUnloadItem = NSMenuItem(
            title: "Auto-Unload Model When Idle (10 min)",
            action: #selector(toggleIdleUnload(_:)),
            keyEquivalent: ""
        )
        idleUnloadItem.target = self
        idleUnloadItem.state = (settings.idleUnloadMinutes > 0) ? .on : .off
        idleUnloadItem.toolTip = "Frees Core ML RAM after 10 minutes without dictation and pre-warms automatically on hotkey press"
        statusMenu.addItem(idleUnloadItem)

        // Restore clipboard toggle
        let restoreItem = NSMenuItem(
            title: "Restore Clipboard After Paste",
            action: #selector(toggleRestoreClipboard(_:)),
            keyEquivalent: ""
        )
        restoreItem.target = self
        restoreItem.state = settings.restoreClipboard ? .on : .off
        statusMenu.addItem(restoreItem)

        // Feedback sounds toggle
        let soundsItem = NSMenuItem(
            title: "Feedback Sounds",
            action: #selector(toggleFeedbackSounds(_:)),
            keyEquivalent: ""
        )
        soundsItem.target = self
        soundsItem.state = settings.playFeedbackSounds ? .on : .off
        statusMenu.addItem(soundsItem)

        statusMenu.addItem(.separator())

        // Permission prompts (shown only when missing)
        if !HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
            let accessibilityItem = NSMenuItem(
                title: "Grant Accessibility Permission…",
                action: #selector(grantAccessibilityPermission(_:)),
                keyEquivalent: ""
            )
            accessibilityItem.target = self
            statusMenu.addItem(accessibilityItem)
        }

        if AudioRecorder.authorizationStatus() != .authorized {
            let micItem = NSMenuItem(
                title: "Grant Microphone Permission…",
                action: #selector(grantMicrophonePermission(_:)),
                keyEquivalent: ""
            )
            micItem.target = self
            statusMenu.addItem(micItem)
        }

        // Reload Model
        let reloadItem = NSMenuItem(
            title: "Reload Model",
            action: #selector(reloadModel(_:)),
            keyEquivalent: ""
        )
        reloadItem.target = self
        reloadItem.isEnabled = (dictationState == .idle)
        statusMenu.addItem(reloadItem)

        statusMenu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Quit NanoFlow",
            action: #selector(quitApp(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        statusMenu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func copyLastTranscript(_ sender: NSMenuItem) {
        guard let transcript = historyManager.latestTranscript, !transcript.isEmpty else { return }
        historyManager.copy(transcript)
    }

    @objc private func openHistoryWindow(_ sender: NSMenuItem) {
        windowController.show(tab: .history)
    }

    @objc private func openVocabularyWindow(_ sender: NSMenuItem) {
        windowController.show(tab: .vocabulary)
    }

    @objc private func selectHotkey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = HotkeyChoice(rawValue: raw),
              choice != settings.hotkey else {
            return
        }
        var next = settings
        next.hotkey = choice
        applySettings(next)
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String, code != settings.language else {
            return
        }
        var next = settings
        next.language = code
        applySettings(next)
    }

    @objc private func toggleCleanTranscripts(_ sender: NSMenuItem) {
        var next = settings
        next.cleanTranscripts.toggle()
        applySettings(next)
    }

    @objc private func toggleSmartFormatting(_ sender: NSMenuItem) {
        var next = settings
        next.smartFormatting.toggle()
        applySettings(next)
    }

    @objc private func toggleIdleUnload(_ sender: NSMenuItem) {
        var next = settings
        next.idleUnloadMinutes = (next.idleUnloadMinutes > 0) ? 0 : 10
        applySettings(next)
    }

    @objc private func toggleRestoreClipboard(_ sender: NSMenuItem) {
        var next = settings
        next.restoreClipboard.toggle()
        applySettings(next)
    }

    @objc private func toggleFeedbackSounds(_ sender: NSMenuItem) {
        var next = settings
        next.playFeedbackSounds.toggle()
        applySettings(next)
    }

    @objc private func grantAccessibilityPermission(_ sender: NSMenuItem) {
        let trusted = HotkeyMonitor.isAccessibilityTrusted(prompt: true)
        if trusted {
            if hotkeyMonitor.start() {
                stopAccessibilityPolling()
            }
            refreshStatusItem()
            return
        }

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startAccessibilityPollingIfNeeded()
    }

    @objc private func grantMicrophonePermission(_ sender: NSMenuItem) {
        switch AudioRecorder.authorizationStatus() {
        case .authorized:
            refreshStatusItem()
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor [weak self] in
                let granted = await AudioRecorder.requestAccess()
                self?.refreshStatusItem()
                if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .denied, .restricted:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        @unknown default:
            break
        }
    }

    @objc private func reloadModel(_ sender: NSMenuItem) {
        startModelWarmUp(forceReload: true)
    }

    @objc private func quitApp(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    // MARK: - Permissions & Hotkey Polling

    private func startHotkeyMonitorOrPollPermissions() {
        if HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
            if hotkeyMonitor.start() {
                stopAccessibilityPolling()
                refreshStatusItem()
                return
            }
        }
        startAccessibilityPollingIfNeeded()
        refreshStatusItem()
    }

    private func startAccessibilityPollingIfNeeded() {
        guard accessibilityPollTask == nil else { return }
        accessibilityPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1500))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if HotkeyMonitor.isAccessibilityTrusted(prompt: false) {
                    if self.hotkeyMonitor.start() {
                        self.accessibilityPollTask = nil
                        self.refreshStatusItem()
                        return
                    }
                }
            }
        }
    }

    private func stopAccessibilityPolling() {
        accessibilityPollTask?.cancel()
        accessibilityPollTask = nil
    }

    // MARK: - Model Warm-Up

    private func startModelWarmUp(forceReload: Bool) {
        warmUpTask?.cancel()
        warmUpGeneration &+= 1
        let generation = warmUpGeneration

        if forceReload {
            transcriptionService.unload()
        }

        guard let modelRoot = transcriptionService.resolveModelRoot(overridePath: settings.modelDirectoryPath) else {
            modelState = .missing
            refreshStatusItem()
            return
        }

        let language = settings.language
        let clean = settings.cleanTranscripts
        modelState = .loading
        refreshStatusItem()

        let service = transcriptionService
        warmUpTask = Task { @MainActor [weak self] in
            do {
                try await service.warmUp(modelRoot: modelRoot, language: language, clean: clean)
                guard !Task.isCancelled, let self, self.warmUpGeneration == generation else {
                    return
                }
                self.modelState = .ready(modelRoot: modelRoot, language: language)
                self.refreshStatusItem()
            } catch {
                guard !Task.isCancelled, let self, self.warmUpGeneration == generation else {
                    return
                }
                self.modelState = .failed(error.localizedDescription)
                self.refreshStatusItem()
            }
        }
    }

    // MARK: - Dictation Flow

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .startRecording(let locked):
            beginRecording(locked: locked)
        case .cancelRecording:
            cancelRecording()
        case .stopRecordingAndTranscribe:
            stopRecordingAndTranscribe()
        }
    }

    private func beginRecording(locked: Bool) {
        // Ignore overlapping starts while already recording or transcribing.
        guard dictationState == .idle else { return }

        guard transcriptionService.resolveModelRoot(overridePath: settings.modelDirectoryPath) != nil else {
            modelState = .missing
            refreshStatusItem()
            overlayHUD.update(state: .error("Nano model not found"))
            return
        }

        // Keep model hot during recording and start warming immediately if it was sleeping.
        transcriptionService.cancelPendingIdleUnload()
        ensureModelWarming()

        switch AudioRecorder.authorizationStatus() {
        case .authorized:
            break
        case .notDetermined:
            hotkeyMonitor.resetState()
            overlayHUD.update(state: .error("Allow Microphone access"))
            Task { @MainActor [weak self] in
                _ = await AudioRecorder.requestAccess()
                self?.refreshStatusItem()
            }
            return
        case .denied, .restricted:
            hotkeyMonitor.resetState()
            overlayHUD.update(state: .error("Microphone permission required"))
            refreshStatusItem()
            return
        @unknown default:
            hotkeyMonitor.resetState()
            overlayHUD.update(state: .error("Microphone unavailable"))
            return
        }

        do {
            try audioRecorder.start()
            activeFormattingContext = currentFormattingContext()
            startSmartFormatterKeepWarmLoop(context: activeFormattingContext)
            dictationState = .recording(locked: locked)
            overlayHUD.update(state: .recording(locked: locked))
            playFeedbackSound(named: locked ? "Pop" : "Tink")
            refreshStatusItem()
        } catch {
            stopSmartFormatterKeepWarmLoop()
            dictationState = .idle
            hotkeyMonitor.resetState()
            overlayHUD.update(state: .error(Self.formatHUDError(error)))
            refreshStatusItem()
        }
    }

    private func cancelRecording() {
        guard case .recording = dictationState else { return }
        stopSmartFormatterKeepWarmLoop()
        audioRecorder.cancel()
        transcriptionService.rescheduleIdleUnload()
        dictationState = .idle
        overlayHUD.update(state: .hidden)
        refreshStatusItem()
    }

    private func stopRecordingAndTranscribe() {
        guard case .recording = dictationState else { return }
        stopSmartFormatterKeepWarmLoop()
        let samples = audioRecorder.stop()

        if AudioChunker.isEffectivelySilent(samples) {
            transcriptionService.rescheduleIdleUnload()
            dictationState = .idle
            overlayHUD.update(state: .hidden)
            refreshStatusItem()
            return
        }

        guard let modelRoot = resolvedActiveModelRoot() else {
            modelState = .missing
            dictationState = .idle
            overlayHUD.update(state: .error("Nano model not found"))
            refreshStatusItem()
            return
        }

        dictationState = .transcribing
        let isStillLoadingModel: Bool = if case .loading = modelState { true } else { false }
        overlayHUD.update(state: isStillLoadingModel ? .loadingModel : .transcribing)
        refreshStatusItem()

        let durationSeconds = Double(samples.count) / Double(AudioChunker.sampleRate)
        let language = settings.language
        let clean = settings.cleanTranscripts
        let useSmartFormatting = settings.smartFormatting && SmartFormatter.isSupportedOnThisMac
        let formattingContext = activeFormattingContext
        let restoreClipboard = settings.restoreClipboard
        let vocabEntries = vocabularyManager.entries
        let vocabHints = VocabularyProcessor.promptHintList(from: vocabEntries)
        let pendingWarmUp = warmUpTask
        let service = transcriptionService
        let formatter = smartFormatter

        Task { @MainActor [weak self] in
            if isStillLoadingModel, let pendingWarmUp {
                await pendingWarmUp.value
                guard let self else { return }
                self.overlayHUD.update(state: .transcribing)
            }

            do {
                let rawText = try await service.transcribe(
                    samples: samples,
                    modelRoot: modelRoot,
                    language: language,
                    clean: clean
                )

                var finalText = VocabularyProcessor.apply(to: rawText, entries: vocabEntries)

                if useSmartFormatting && !finalText.isEmpty {
                    let formatted = await formatter.format(
                        finalText,
                        context: formattingContext,
                        vocabulary: vocabHints
                    )
                    // Re-apply deterministic vocabulary rules after LLM formatting so aliases always win.
                    finalText = VocabularyProcessor.apply(to: formatted, entries: vocabEntries)
                }

                guard let self else { return }

                self.modelState = .ready(modelRoot: modelRoot, language: language)
                self.dictationState = .idle
                self.overlayHUD.update(state: .hidden)

                if !finalText.isEmpty {
                    self.historyManager.append(
                        text: finalText,
                        durationSeconds: durationSeconds,
                        language: language
                    )
                    self.playFeedbackSound(named: "Glass", volume: 0.3)
                    self.textInjector.paste(finalText, restoreClipboard: restoreClipboard)
                }

                self.refreshStatusItem()
            } catch {
                guard let self else { return }
                self.dictationState = .idle
                self.overlayHUD.update(state: .error(Self.formatHUDError(error)))
                self.refreshStatusItem()
            }
        }
    }

    private func resolvedActiveModelRoot() -> URL? {
        switch modelState {
        case .ready(let root, _), .unloadedIdle(let root, _):
            return root
        case .missing, .loading, .failed:
            return transcriptionService.resolveModelRoot(overridePath: settings.modelDirectoryPath)
        }
    }

    private func playFeedbackSound(named name: String, volume: Float = 0.45) {
        guard settings.playFeedbackSounds else { return }
        guard let sound = NSSound(named: NSSound.Name(name)) else { return }
        sound.stop()
        sound.volume = volume
        sound.play()
    }

    private static func truncatedPreview(_ text: String, maxLength: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        guard singleLine.count > maxLength else { return singleLine }
        let prefixEnd = singleLine.index(singleLine.startIndex, offsetBy: max(1, maxLength - 1))
        return String(singleLine[..<prefixEnd]) + "…"
    }

    private static func formatHUDError(_ error: Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            return "Transcription failed"
        }
        if raw.count <= 64 {
            return raw
        }
        let endIndex = raw.index(raw.startIndex, offsetBy: 63)
        return String(raw[..<endIndex]) + "…"
    }
}

// MARK: - CLI --test-format Mode

private struct TestFormatOptions: Sendable {
    let text: String
    let context: FormattingContext
    let prewarm: Bool

    static func parse(arguments: [String]) -> TestFormatOptions? {
        var text: String?
        var context: FormattingContext = .general
        var prewarm = true

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--test-format":
                if index + 1 < arguments.count {
                    text = arguments[index + 1]
                    index += 2
                } else {
                    fputs("Error: --test-format requires a transcript string.\n", stderr)
                    Foundation.exit(2)
                }
            case "--context":
                if index + 1 < arguments.count {
                    let raw = arguments[index + 1].lowercased()
                    guard let parsed = FormattingContext(rawValue: raw) else {
                        fputs("Error: invalid --context '\(raw)'. Choose general, email, chat, or code.\n", stderr)
                        Foundation.exit(2)
                    }
                    context = parsed
                    index += 2
                } else {
                    fputs("Error: --context requires a value.\n", stderr)
                    Foundation.exit(2)
                }
            case "--cold":
                prewarm = false
                index += 1
            default:
                index += 1
            }
        }

        guard let text else { return nil }
        return TestFormatOptions(text: text, context: context, prewarm: prewarm)
    }
}

private enum TestFormatRunner {
    static func runSync(options: TestFormatOptions) -> Int32 {
        let semaphore = DispatchSemaphore(value: 0)
        let exitCodeLock = OSAllocatedUnfairLock<Int32>(initialState: 1)

        Task.detached(priority: .userInitiated) {
            let code = await runAsync(options: options)
            exitCodeLock.withLock { $0 = code }
            semaphore.signal()
        }

        semaphore.wait()
        fflush(stdout)
        fflush(stderr)
        return exitCodeLock.withLock { $0 }
    }

    private static func runAsync(options: TestFormatOptions) async -> Int32 {
        print("Apple Intelligence: \(SmartFormatter.availabilitySummary)")
        let formatter = SmartFormatter()
        let vocabEntries = VocabularyStore.load()
        let vocabHints = VocabularyProcessor.promptHintList(from: vocabEntries)
        let clock = ContinuousClock()

        if options.prewarm {
            let prewarmStart = clock.now
            await formatter.prewarm(context: options.context, vocabulary: vocabHints, force: true)
            // Brief settle pause simulating user speaking while prewarm runs in modelmanagerd.
            try? await Task.sleep(for: .milliseconds(800))
            let prewarmSec = durationSeconds(clock.now - prewarmStart)
            print(String(format: "Prewarmed (%.3fs incl. 0.8s speech window)", prewarmSec))
        }

        let start = clock.now
        let formatted = await formatter.format(
            options.text,
            context: options.context,
            vocabulary: vocabHints
        )
        let elapsed = durationSeconds(clock.now - start)

        print(String(format: "Context: %@ · Format latency: %.3fs", options.context.rawValue, elapsed))
        print("Output:\n\(formatted)")
        return 0
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

// MARK: - CLI --test-wav Mode

private struct TestWAVOptions: Sendable {
    let wavPath: String
    let language: String
    let clean: Bool
    let smartFormat: Bool
    let applyVocab: Bool
    let modelOverride: String?

    static func parse(arguments: [String]) -> TestWAVOptions? {
        var wavPath: String?
        var language = "en"
        var clean = true
        var smartFormat = false
        var applyVocab = false
        var modelOverride: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--test-wav":
                if index + 1 < arguments.count {
                    wavPath = arguments[index + 1]
                    index += 2
                } else {
                    fputs("Error: --test-wav requires a file path.\n", stderr)
                    Foundation.exit(2)
                }
            case "--lang":
                if index + 1 < arguments.count {
                    language = arguments[index + 1]
                    index += 2
                } else {
                    fputs("Error: --lang requires a language code.\n", stderr)
                    Foundation.exit(2)
                }
            case "--verbatim":
                clean = false
                index += 1
            case "--clean":
                clean = true
                index += 1
            case "--smart-format":
                smartFormat = true
                index += 1
            case "--vocab":
                applyVocab = true
                index += 1
            case "--model":
                if index + 1 < arguments.count {
                    modelOverride = arguments[index + 1]
                    index += 2
                } else {
                    fputs("Error: --model requires a directory path.\n", stderr)
                    Foundation.exit(2)
                }
            default:
                index += 1
            }
        }

        guard let wavPath else { return nil }
        return TestWAVOptions(
            wavPath: wavPath,
            language: language,
            clean: clean,
            smartFormat: smartFormat,
            applyVocab: applyVocab,
            modelOverride: modelOverride
        )
    }
}

private enum TestWAVRunner {
    static func runSync(options: TestWAVOptions) -> Int32 {
        let semaphore = DispatchSemaphore(value: 0)
        let exitCodeLock = OSAllocatedUnfairLock<Int32>(initialState: 1)

        Task.detached(priority: .userInitiated) {
            let code = await runAsync(options: options)
            exitCodeLock.withLock { $0 = code }
            semaphore.signal()
        }

        semaphore.wait()
        fflush(stdout)
        fflush(stderr)
        return exitCodeLock.withLock { $0 }
    }

    private static func runAsync(options: TestWAVOptions) async -> Int32 {
        let expandedWAVPath = (options.wavPath as NSString).expandingTildeInPath
        let wavURL = URL(fileURLWithPath: expandedWAVPath)

        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            fputs("Error: WAV file not found at \(wavURL.path)\n", stderr)
            return 1
        }

        let service = TranscriptionService()
        service.setIdleUnload(interval: 0)
        let settingsOverride = options.modelOverride ?? AppSettings.load().modelDirectoryPath
        guard let modelRoot = service.resolveModelRoot(overridePath: settingsOverride) else {
            fputs("Error: Compiled Nano model not found.\n", stderr)
            return 1
        }

        do {
            let samples = try loadWAVAs16kMono(url: wavURL)
            let audioSeconds = Double(samples.count) / Double(AudioChunker.sampleRate)

            let clock = ContinuousClock()
            let loadStart = clock.now
            try await service.warmUp(modelRoot: modelRoot, language: options.language, clean: options.clean)
            let loadDuration = clock.now - loadStart

            let transcribeStart = clock.now
            var transcript = try await service.transcribe(
                samples: samples,
                modelRoot: modelRoot,
                language: options.language,
                clean: options.clean
            )
            let transcribeDuration = clock.now - transcribeStart

            let vocabEntries = options.applyVocab ? VocabularyStore.load() : []
            if options.applyVocab {
                transcript = VocabularyProcessor.apply(to: transcript, entries: vocabEntries)
            }

            var formatSec: Double?
            if options.smartFormat {
                let formatter = SmartFormatter()
                let formatStart = clock.now
                let formatted = await formatter.format(
                    transcript,
                    vocabulary: VocabularyProcessor.promptHintList(from: vocabEntries)
                )
                formatSec = durationSeconds(clock.now - formatStart)
                transcript = options.applyVocab
                    ? VocabularyProcessor.apply(to: formatted, entries: vocabEntries)
                    : formatted
            }

            let loadSec = durationSeconds(loadDuration)
            let transcribeSec = durationSeconds(transcribeDuration)
            let rtf = audioSeconds > 0 ? transcribeSec / audioSeconds : 0

            print(String(format: "Model: %@", modelRoot.path))
            print(String(format: "Audio: %.2fs (%d samples) · lang=%@ · style=%@", audioSeconds, samples.count, options.language, options.clean ? "clean" : "verbatim"))
            if let formatSec {
                print(String(format: "Warm-up: %.3fs · Transcribe: %.3fs (RTF %.3fx) · SmartFormat: %.3fs", loadSec, transcribeSec, rtf, formatSec))
            } else {
                print(String(format: "Warm-up: %.3fs · Transcribe: %.3fs (RTF %.3fx)", loadSec, transcribeSec, rtf))
            }
            print("Transcript: \(transcript)")
            return 0
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private static func loadWAVAs16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let processingFormat = file.processingFormat
        let totalFrames = AVAudioFrameCount(file.length)
        guard totalFrames > 0 else { return [] }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: totalFrames) else {
            throw TranscriptionError.runtimeFailed("Unable to allocate PCM buffer for \(url.lastPathComponent)")
        }
        try file.read(into: inputBuffer)

        let isTargetFormat =
            processingFormat.commonFormat == .pcmFormatFloat32 &&
            processingFormat.sampleRate == Double(AudioChunker.sampleRate) &&
            processingFormat.channelCount == 1 &&
            !processingFormat.isInterleaved

        if isTargetFormat {
            guard let channelData = inputBuffer.floatChannelData?[0] else {
                return []
            }
            return Array(UnsafeBufferPointer(start: channelData, count: Int(inputBuffer.frameLength)))
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioChunker.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw TranscriptionError.runtimeFailed("Unable to create 16 kHz mono target format.")
        }

        guard let converter = AVAudioConverter(from: processingFormat, to: targetFormat) else {
            throw TranscriptionError.runtimeFailed("Unable to create audio converter for \(url.lastPathComponent).")
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let ratio = targetFormat.sampleRate / processingFormat.sampleRate
        let expectedFrames = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: expectedFrames) else {
            throw TranscriptionError.runtimeFailed("Unable to allocate resampled PCM buffer.")
        }

        var outputSamples: [Float] = []
        outputSamples.reserveCapacity(Int(expectedFrames))

        var suppliedInput = false
        while true {
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if suppliedInput {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                suppliedInput = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            if let conversionError {
                throw TranscriptionError.runtimeFailed(conversionError.localizedDescription)
            }

            if outputBuffer.frameLength > 0, let channelData = outputBuffer.floatChannelData?[0] {
                outputSamples.append(contentsOf: UnsafeBufferPointer(
                    start: channelData,
                    count: Int(outputBuffer.frameLength)
                ))
            }

            if status == .endOfStream || status == .error || outputBuffer.frameLength == 0 {
                break
            }
        }

        return outputSamples
    }
}
