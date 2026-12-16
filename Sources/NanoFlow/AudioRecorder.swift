import AVFoundation
import Foundation
import NanoFlowCore
import os

public enum AudioRecorderError: LocalizedError, Sendable {
    case permissionDenied
    case invalidInputFormat
    case converterCreationFailed
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone access was denied. Enable it in System Settings → Privacy & Security → Microphone."
        case .invalidInputFormat:
            return "The active microphone reported an invalid audio format."
        case .converterCreationFailed:
            return "Failed to create an audio resampler for 16 kHz mono capture."
        case .engineStartFailed(let reason):
            return "Failed to start audio capture engine: \(reason)"
        }
    }
}

public final class AudioRecorder: @unchecked Sendable {
    private static let targetSampleRate: Double = 16_000
    private static let tapBufferSize: AVAudioFrameCount = 1024
    private static let outputCapacityPadding: AVAudioFrameCount = 32
    /// Cap recordings at 10 minutes of 16 kHz mono Float32 (~38.4 MB) to prevent unbounded memory growth.
    private static let maxSampleCount: Int = 16_000 * 600
    private static let initialSampleCapacity: Int = 16_000 * 5

    private struct SampleState: Sendable {
        var activeSessionID: UInt64?
        var samples: [Float] = []
    }

    private let lifecycleLock = NSLock()
    private var engine: AVAudioEngine?
    private var nextSessionID: UInt64 = 0

    private let sampleStateLock = OSAllocatedUnfairLock<SampleState>(initialState: SampleState())
    private let levelCallbackLock = OSAllocatedUnfairLock<(@Sendable (Float) -> Void)?>(initialState: nil)

    public var onLevel: (@Sendable (Float) -> Void)? {
        get { levelCallbackLock.withLock { $0 } }
        set { levelCallbackLock.withLock { $0 = newValue } }
    }

    public init() {}

    deinit {
        lifecycleLock.withLock {
            _ = teardownEngineLocked(discardSamples: true)
        }
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Starts capturing from the default macOS input device and resampling to 16 kHz mono Float32.
    public func start() throws {
        guard Self.authorizationStatus() == .authorized else {
            throw AudioRecorderError.permissionDenied
        }

        try lifecycleLock.withLock {
            // Tear down any previous recording cleanly so an old engine can never leak.
            _ = teardownEngineLocked(discardSamples: true)

            let newEngine = AVAudioEngine()
            let inputNode = newEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)

            guard inputFormat.sampleRate.isFinite,
                  inputFormat.sampleRate > 0,
                  inputFormat.channelCount > 0
            else {
                throw AudioRecorderError.invalidInputFormat
            }

            let targetFormat = Self.makeTargetFormat()
            let isAlreadyTargetFormat =
                inputFormat.commonFormat == .pcmFormatFloat32 &&
                inputFormat.sampleRate == Self.targetSampleRate &&
                inputFormat.channelCount == 1 &&
                !inputFormat.isInterleaved

            let converter: AVAudioConverter?
            if isAlreadyTargetFormat {
                converter = nil
            } else {
                guard let createdConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                    throw AudioRecorderError.converterCreationFailed
                }
                createdConverter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
                converter = createdConverter
            }

            nextSessionID &+= 1
            if nextSessionID == 0 {
                nextSessionID = 1
            }
            let sessionID = nextSessionID

            sampleStateLock.withLock { state in
                state.activeSessionID = sessionID
                state.samples = []
                state.samples.reserveCapacity(Self.initialSampleCapacity)
            }

            let inputSampleRate = inputFormat.sampleRate
            let sampleStateLock = self.sampleStateLock
            let levelCallbackLock = self.levelCallbackLock

            inputNode.installTap(
                onBus: 0,
                bufferSize: Self.tapBufferSize,
                format: inputFormat
            ) { buffer, _ in
                Self.handleTapBuffer(
                    buffer,
                    converter: converter,
                    inputSampleRate: inputSampleRate,
                    targetFormat: targetFormat,
                    sessionID: sessionID,
                    sampleStateLock: sampleStateLock,
                    levelCallbackLock: levelCallbackLock
                )
            }

            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                inputNode.removeTap(onBus: 0)
                newEngine.stop()
                sampleStateLock.withLock { state in
                    if state.activeSessionID == sessionID {
                        state.activeSessionID = nil
                        state.samples = []
                    }
                }
                throw AudioRecorderError.engineStartFailed(error.localizedDescription)
            }

            self.engine = newEngine
        }
    }

    /// Stops capture immediately and returns all recorded 16 kHz mono Float32 samples.
    public func stop() -> [Float] {
        lifecycleLock.withLock {
            teardownEngineLocked(discardSamples: false)
        }
    }

    /// Stops capture immediately and discards all recorded audio.
    public func cancel() {
        lifecycleLock.withLock {
            _ = teardownEngineLocked(discardSamples: true)
        }
    }

    private static func makeTargetFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    private func teardownEngineLocked(discardSamples: Bool) -> [Float] {
        if discardSamples {
            sampleStateLock.withLock { state in
                state.activeSessionID = nil
                state.samples = []
            }
        }

        if let currentEngine = engine {
            currentEngine.inputNode.removeTap(onBus: 0)
            currentEngine.stop()
            engine = nil
        }

        return sampleStateLock.withLock { state in
            state.activeSessionID = nil
            if discardSamples {
                state.samples = []
                return []
            }
            let recorded = state.samples
            state.samples = []
            return recorded
        }
    }

    private static func handleTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter?,
        inputSampleRate: Double,
        targetFormat: AVAudioFormat,
        sessionID: UInt64,
        sampleStateLock: OSAllocatedUnfairLock<SampleState>,
        levelCallbackLock: OSAllocatedUnfairLock<(@Sendable (Float) -> Void)?>
    ) {
        guard buffer.frameLength > 0 else { return }

        if let converter {
            let outputCapacity =
                AVAudioFrameCount(ceil(Double(buffer.frameLength) * (targetSampleRate / inputSampleRate)))
                + outputCapacityPadding
            guard outputCapacity > 0,
                  let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity)
            else {
                return
            }

            var conversionError: NSError?
            var hasSuppliedInput = false
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
                if hasSuppliedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                hasSuppliedInput = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard conversionError == nil,
                  status != .error,
                  outBuffer.frameLength > 0,
                  let channelData = outBuffer.floatChannelData?[0]
            else {
                return
            }

            let pointer = UnsafeBufferPointer<Float>(
                start: channelData,
                count: Int(outBuffer.frameLength)
            )
            recordAndEmitLevel(
                pointer,
                sessionID: sessionID,
                sampleStateLock: sampleStateLock,
                levelCallbackLock: levelCallbackLock
            )
        } else {
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let pointer = UnsafeBufferPointer<Float>(
                start: channelData,
                count: Int(buffer.frameLength)
            )
            recordAndEmitLevel(
                pointer,
                sessionID: sessionID,
                sampleStateLock: sampleStateLock,
                levelCallbackLock: levelCallbackLock
            )
        }
    }

    private static func recordAndEmitLevel(
        _ pointer: UnsafeBufferPointer<Float>,
        sessionID: UInt64,
        sampleStateLock: OSAllocatedUnfairLock<SampleState>,
        levelCallbackLock: OSAllocatedUnfairLock<(@Sendable (Float) -> Void)?>
    ) {
        guard !pointer.isEmpty else { return }

        let stillActive = sampleStateLock.withLockUnchecked { state in
            appendFiniteSamples(from: pointer, into: &state, sessionID: sessionID)
        }
        guard stillActive else { return }

        if let callback = levelCallbackLock.withLock({ $0 }) {
            let level = AudioChunker.normalizedRMS(pointer)
            if level.isFinite {
                callback(level)
            }
        }
    }

    private static func appendFiniteSamples(
        from pointer: UnsafeBufferPointer<Float>,
        into state: inout SampleState,
        sessionID: UInt64
    ) -> Bool {
        guard state.activeSessionID == sessionID else {
            return false
        }

        let remaining = maxSampleCount - state.samples.count
        guard remaining > 0 else {
            return true
        }

        let countToInspect = min(pointer.count, remaining)
        var allFinite = true
        for index in 0..<countToInspect where !pointer[index].isFinite {
            allFinite = false
            break
        }

        if allFinite {
            state.samples.append(contentsOf: pointer.prefix(countToInspect))
        } else {
            var added = 0
            for sample in pointer where sample.isFinite {
                state.samples.append(sample)
                added += 1
                if added >= remaining {
                    break
                }
            }
        }
        return true
    }
}
