import AppKit
import AVFoundation
import Foundation
import NanoFlowCore
import os

@main
enum NanoFlowMain {
    @MainActor
    static func main() {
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
        case failed(String)
    }

    private enum DictationState: Equatable {
        case idle
        case recording(locked: Bool)
        case transcribing
    }

    private var settings: AppSettings = AppSettings.load()
    private let hotkeyMonitor = HotkeyMonitor()
    private let audioRecorder = AudioRecorder()
    private let transcriptionService = TranscriptionService()
    private let textInjector = TextInjector()
    private let overlayHUD = OverlayHUD()

    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()

    private var modelState: ModelState = .loading
    private var dictationState: DictationState = .idle
    private var lastTranscript: String?

    private var warmUpTask: Task<Void, Never>?
    private var warmUpGeneration: UInt64 = 0
    private var accessibilityPollTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        audioRecorder.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in
                self?.overlayHUD.updateLevel(level)
            }
        }

        hotkeyMonitor.onAction = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        setupStatusItem()
        startHotkeyMonitorOrPollPermissions()
        startModelWarmUp(forceReload: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityPollTask?.cancel()
        accessibilityPollTask = nil
        warmUpTask?.cancel()
        warmUpTask = nil
        hotkeyMonitor.stop()
        audioRecorder.cancel()
        transcriptionService.unload()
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
        case .loading, .ready:
            return false
        }
    }

    private func statusHeaderTitle() -> String {
        switch dictationState {
        case .recording(let locked):
            return locked ? "Recording (Locked) · Tap Right ⌥" : "Recording · Release Right ⌥"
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
            return "Ready · Hold or 2× Right ⌥"
        }
    }

    private func rebuildMenu() {
        statusMenu.removeAllItems()

        // Status header
        let headerItem = NSMenuItem(title: statusHeaderTitle(), action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        statusMenu.addItem(headerItem)

        // Last transcript preview (click to copy again)
        if let transcript = lastTranscript, !transcript.isEmpty {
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

        // Clean transcripts toggle (uses Cohere Transcribe 2 Nano's native clean prompt token)
        let cleanItem = NSMenuItem(
            title: "Clean Transcripts (Remove Fillers)",
            action: #selector(toggleCleanTranscripts(_:)),
            keyEquivalent: ""
        )
        cleanItem.target = self
        cleanItem.state = settings.cleanTranscripts ? .on : .off
        statusMenu.addItem(cleanItem)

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
        guard let transcript = lastTranscript, !transcript.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcript, forType: .string)
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String, code != settings.language else {
            return
        }
        settings.language = code
        settings.save()
        startModelWarmUp(forceReload: false)
    }

    @objc private func toggleCleanTranscripts(_ sender: NSMenuItem) {
        settings.cleanTranscripts.toggle()
        settings.save()
        startModelWarmUp(forceReload: false)
    }

    @objc private func toggleRestoreClipboard(_ sender: NSMenuItem) {
        settings.restoreClipboard.toggle()
        settings.save()
        refreshStatusItem()
    }

    @objc private func toggleFeedbackSounds(_ sender: NSMenuItem) {
        settings.playFeedbackSounds.toggle()
        settings.save()
        refreshStatusItem()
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
            dictationState = .recording(locked: locked)
            overlayHUD.update(state: .recording(locked: locked))
            playFeedbackSound(named: locked ? "Pop" : "Tink")
            refreshStatusItem()
        } catch {
            dictationState = .idle
            hotkeyMonitor.resetState()
            overlayHUD.update(state: .error(Self.formatHUDError(error)))
            refreshStatusItem()
        }
    }

    private func cancelRecording() {
        guard case .recording = dictationState else { return }
        audioRecorder.cancel()
        dictationState = .idle
        overlayHUD.update(state: .hidden)
        refreshStatusItem()
    }

    private func stopRecordingAndTranscribe() {
        guard case .recording = dictationState else { return }
        let samples = audioRecorder.stop()

        if AudioChunker.isEffectivelySilent(samples) {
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

        let language = settings.language
        let clean = settings.cleanTranscripts
        let restoreClipboard = settings.restoreClipboard
        let pendingWarmUp = warmUpTask
        let service = transcriptionService

        Task { @MainActor [weak self] in
            if isStillLoadingModel, let pendingWarmUp {
                await pendingWarmUp.value
                guard let self else { return }
                self.overlayHUD.update(state: .transcribing)
            }

            do {
                let text = try await service.transcribe(
                    samples: samples,
                    modelRoot: modelRoot,
                    language: language,
                    clean: clean
                )
                guard let self else { return }

                self.modelState = .ready(modelRoot: modelRoot, language: language)
                self.dictationState = .idle
                self.overlayHUD.update(state: .hidden)

                if !text.isEmpty {
                    self.lastTranscript = text
                    self.playFeedbackSound(named: "Glass", volume: 0.3)
                    self.textInjector.paste(text, restoreClipboard: restoreClipboard)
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
        if case .ready(let root, _) = modelState {
            return root
        }
        return transcriptionService.resolveModelRoot(overridePath: settings.modelDirectoryPath)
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

// MARK: - CLI --test-wav Mode

private struct TestWAVOptions: Sendable {
    let wavPath: String
    let language: String
    let clean: Bool
    let modelOverride: String?

    static func parse(arguments: [String]) -> TestWAVOptions? {
        var wavPath: String?
        var language = "en"
        var clean = true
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
        return TestWAVOptions(wavPath: wavPath, language: language, clean: clean, modelOverride: modelOverride)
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
            let transcript = try await service.transcribe(
                samples: samples,
                modelRoot: modelRoot,
                language: options.language,
                clean: options.clean
            )
            let transcribeDuration = clock.now - transcribeStart

            let loadSec = durationSeconds(loadDuration)
            let transcribeSec = durationSeconds(transcribeDuration)
            let rtf = audioSeconds > 0 ? transcribeSec / audioSeconds : 0

            print(String(format: "Model: %@", modelRoot.path))
            print(String(format: "Audio: %.2fs (%d samples) · lang=%@ · style=%@", audioSeconds, samples.count, options.language, options.clean ? "clean" : "verbatim"))
            print(String(format: "Warm-up: %.3fs · Transcribe: %.3fs (RTF %.3fx)", loadSec, transcribeSec, rtf))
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
