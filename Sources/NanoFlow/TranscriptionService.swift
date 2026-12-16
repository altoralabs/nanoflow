import Foundation
import NanoFlowCore
import NanoRuntime

public enum TranscriptionError: LocalizedError, Sendable {
    case modelNotFound
    case emptyAudio
    case runtimeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound:
            return "Compiled Nano model directory not found."
        case .emptyAudio:
            return "No audio samples available to transcribe."
        case .runtimeFailed(let detail):
            return "Nano transcription failed: \(detail)"
        }
    }
}

public final class TranscriptionService: @unchecked Sendable {
    private let inferenceQueue = DispatchQueue(
        label: "com.altora.nanoflow.inference",
        qos: .userInitiated
    )

    // Guarded exclusively by `inferenceQueue`.
    private var cachedRuntime: NanoRuntime?
    private var cachedModelRoot: URL?
    private var cachedLanguage: String?
    private var cachedClean: Bool?
    private var idleUnloadWorkItem: DispatchWorkItem?
    private var idleUnloadInterval: TimeInterval = 600 // 10 minutes
    private var onIdleUnloadCallback: (@Sendable () -> Void)?

    public init() {}

    public func setIdleUnload(interval: TimeInterval, onUnload: (@Sendable () -> Void)? = nil) {
        inferenceQueue.async {
            self.idleUnloadInterval = max(0, interval)
            if let onUnload {
                self.onIdleUnloadCallback = onUnload
            }
            if self.cachedRuntime != nil {
                self.scheduleIdleUnloadOnQueue()
            }
        }
    }

    public func resolveModelRoot(overridePath: String?) -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = []

        if let overridePath {
            let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let expanded = (trimmed as NSString).expandingTildeInPath
                candidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
            }
        }

        // Prefer the stable Application Support model directory when present so rebuilding or
        // moving NanoFlow.app preserves Core ML's E5/ANE compiled cache (~1s load vs ~50s AOT recompile).
        let appSupportModel = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NanoFlow/model", isDirectory: true)
        candidates.append(appSupportModel)

        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("model", isDirectory: true))
        }

        let cwdModel = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("models/compiled-m5", isDirectory: true)
        candidates.append(cwdModel)

        if let executableURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            var dir = executableURL.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(dir.appendingPathComponent("models/compiled-m5", isDirectory: true))
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    break
                }
                dir = parent
            }
        }

        var seenPaths = Set<String>()
        for candidate in candidates {
            let standardized = candidate.standardizedFileURL
            if seenPaths.insert(standardized.path).inserted, Self.isValidModelRoot(standardized) {
                return standardized
            }
        }

        return nil
    }

    public func warmUp(modelRoot: URL, language: String, clean: Bool = true) async throws {
        let standardizedRoot = modelRoot.standardizedFileURL
        guard Self.isValidModelRoot(standardizedRoot) else {
            throw TranscriptionError.modelNotFound
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            inferenceQueue.async {
                self.cancelIdleUnloadOnQueue()
                do {
                    _ = try self.runtimeOnQueue(modelRoot: standardizedRoot, language: language, clean: clean)
                    self.scheduleIdleUnloadOnQueue()
                    continuation.resume()
                } catch let error as TranscriptionError {
                    continuation.resume(throwing: error)
                } catch {
                    continuation.resume(throwing: TranscriptionError.runtimeFailed(String(describing: error)))
                }
            }
        }
    }

    /// Chunks audio with AudioChunker.chunk, transcribes each window via warm NanoRuntime,
    /// and returns cleaned text via TranscriptCleaner.joinAndClean.
    public func transcribe(
        samples: [Float],
        modelRoot: URL,
        language: String,
        clean: Bool = true
    ) async throws -> String {
        if AudioChunker.isEffectivelySilent(samples) {
            return ""
        }

        let chunks = AudioChunker.chunk(samples)
        guard !chunks.isEmpty else {
            throw TranscriptionError.emptyAudio
        }

        let activeChunks = chunks.filter { !AudioChunker.isEffectivelySilent($0) }
        if activeChunks.isEmpty {
            return ""
        }

        let standardizedRoot = modelRoot.standardizedFileURL
        guard Self.isValidModelRoot(standardizedRoot) else {
            throw TranscriptionError.modelNotFound
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            inferenceQueue.async {
                self.cancelIdleUnloadOnQueue()
                do {
                    let runtime = try self.runtimeOnQueue(
                        modelRoot: standardizedRoot,
                        language: language,
                        clean: clean
                    )
                    let results = try runtime.transcribe(activeChunks)
                    let cleaned = TranscriptCleaner.joinAndClean(results.map(\.text))
                    self.scheduleIdleUnloadOnQueue()
                    continuation.resume(returning: cleaned)
                } catch let error as TranscriptionError {
                    self.scheduleIdleUnloadOnQueue()
                    continuation.resume(throwing: error)
                } catch {
                    self.scheduleIdleUnloadOnQueue()
                    continuation.resume(throwing: TranscriptionError.runtimeFailed(String(describing: error)))
                }
            }
        }
    }

    public func unload() {
        inferenceQueue.async { [weak self] in
            self?.clearCachedRuntimeOnQueue()
        }
    }

    /// Cancels any pending idle unload while the user is actively pressing Right Option or recording,
    /// so the model can never be evicted mid-utterance.
    public func cancelPendingIdleUnload() {
        inferenceQueue.async { [weak self] in
            self?.cancelIdleUnloadOnQueue()
        }
    }

    /// Reschedules the idle unload timer if a model is currently loaded (e.g. after a cancelled recording).
    public func rescheduleIdleUnload() {
        inferenceQueue.async { [weak self] in
            self?.scheduleIdleUnloadOnQueue()
        }
    }

    // MARK: - Private Helpers

    private func runtimeOnQueue(modelRoot: URL, language: String, clean: Bool) throws -> NanoRuntime {
        if let existing = cachedRuntime,
           cachedModelRoot == modelRoot,
           cachedLanguage == language,
           cachedClean == clean {
            return existing
        }

        guard Self.isValidModelRoot(modelRoot) else {
            throw TranscriptionError.modelNotFound
        }

        // Release any previous session before allocating the next Core ML runtime.
        clearCachedRuntimeOnQueue()

        let runtime = try NanoRuntime(
            root: modelRoot,
            mode: .single,
            language: language,
            style: clean ? .clean : .verbatim,
            computeTimestamps: false
        )
        cachedRuntime = runtime
        cachedModelRoot = modelRoot
        cachedLanguage = language
        cachedClean = clean
        return runtime
    }

    private func clearCachedRuntimeOnQueue() {
        cancelIdleUnloadOnQueue()
        cachedRuntime = nil
        cachedModelRoot = nil
        cachedLanguage = nil
        cachedClean = nil
    }

    private func cancelIdleUnloadOnQueue() {
        idleUnloadWorkItem?.cancel()
        idleUnloadWorkItem = nil
    }

    private func scheduleIdleUnloadOnQueue() {
        cancelIdleUnloadOnQueue()
        guard idleUnloadInterval > 0, cachedRuntime != nil else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.cachedRuntime != nil else { return }
            self.cachedRuntime = nil
            self.cachedModelRoot = nil
            self.cachedLanguage = nil
            self.cachedClean = nil
            self.idleUnloadWorkItem = nil
            self.onIdleUnloadCallback?()
        }
        idleUnloadWorkItem = workItem
        inferenceQueue.asyncAfter(deadline: .now() + idleUnloadInterval, execute: workItem)
    }

    private static func isValidModelRoot(_ root: URL) -> Bool {
        let fileManager = FileManager.default

        var isProfileDir: ObjCBool = false
        let profilePath = root.appendingPathComponent("profile.txt").path
        guard fileManager.fileExists(atPath: profilePath, isDirectory: &isProfileDir),
              !isProfileDir.boolValue else {
            return false
        }

        var isModelDir: ObjCBool = false
        let modelPath = root.appendingPathComponent("data/model").path
        guard fileManager.fileExists(atPath: modelPath, isDirectory: &isModelDir),
              isModelDir.boolValue else {
            return false
        }

        var isInputsDir: ObjCBool = false
        let inputsPath = root.appendingPathComponent("compare/twin/search/inputs").path
        guard fileManager.fileExists(atPath: inputsPath, isDirectory: &isInputsDir),
              isInputsDir.boolValue else {
            return false
        }

        return true
    }
}
