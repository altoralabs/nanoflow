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

    public init() {}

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

        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("model", isDirectory: true))
        }

        let appSupportModel = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NanoFlow/model", isDirectory: true)
        candidates.append(appSupportModel)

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
                do {
                    _ = try self.runtimeOnQueue(modelRoot: standardizedRoot, language: language, clean: clean)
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
                do {
                    let runtime = try self.runtimeOnQueue(
                        modelRoot: standardizedRoot,
                        language: language,
                        clean: clean
                    )
                    let results = try runtime.transcribe(activeChunks)
                    let cleaned = TranscriptCleaner.joinAndClean(results.map(\.text))
                    continuation.resume(returning: cleaned)
                } catch let error as TranscriptionError {
                    continuation.resume(throwing: error)
                } catch {
                    continuation.resume(throwing: TranscriptionError.runtimeFailed(String(describing: error)))
                }
            }
        }
    }

    public func unload() {
        inferenceQueue.async { [weak self] in
            self?.cachedRuntime = nil
            self?.cachedModelRoot = nil
            self?.cachedLanguage = nil
            self?.cachedClean = nil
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
        cachedRuntime = nil
        cachedModelRoot = nil
        cachedLanguage = nil
        cachedClean = nil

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
