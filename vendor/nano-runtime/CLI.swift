// Copyright 2026 Whisper Notes. Apache-2.0
// Local example only. The benchmark has a separate, fixed-window input manifest and clock.
import AVFoundation
import Foundation

private struct Job {
    let index: Int, window: Int, offset: Int64
    let audio: [Float]
    func write(_ result: NanoResult, encoder: JSONEncoder) throws {
        struct Line: Encodable {
            let index: Int, window: Int
            let start: Double, end: Double
            let text: String, alignment: String
            let words: [NanoResult.Word]
        }
        let start = Double(offset) / 16000
        let end = Double(offset + Int64(audio.count)) / 16000
        let words = result.words.map {
            NanoResult.Word(text: $0.text, start: start + $0.start, end: start + $0.end)
        }
        let line = Line(index: index, window: window, start: start, end: end,
                        text: result.text, alignment: result.alignment, words: words)
        var data = try encoder.encode(line)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

// Look for a quiet 50 ms interval after 26 s. A cut can split a word in continuous speech.
private func quietCut(_ samples: [Float]) -> Int {
    var minimum = Double.infinity
    var cut = 30 * 16000
    for center in stride(from: cut, through: 26 * 16000, by: -160) {
        var energy = 0.0
        for sample in samples[(center-400)..<(center+400)] {
            energy += Double(sample) * Double(sample)
        }
        if energy < minimum {
            minimum = energy
            cut = center
        }
    }
    return cut
}

private func read(_ url: URL, index: Int, emit: (Job) throws -> Void) throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let header = try file.read(upToCount: 12) ?? Data()
    try require(header.count == 12 && header.prefix(4) == Data("RIFF".utf8) &&
                header.suffix(4) == Data("WAVE".utf8), "Expected a RIFF/WAVE file")
    let input = try AVAudioFile(forReading: url)
    let format = input.processingFormat
    try require(input.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM &&
                format.channelCount == 1 && format.sampleRate == 16000 &&
                format.commonFormat == .pcmFormatFloat32 && input.length >= 320,
                "Expected mono 16 kHz PCM WAV, at least 20 ms")
    let length = input.length
    var offset: Int64 = 0
    var window = 0
    while offset < length {
        let count = AVAudioFrameCount(min(560000, length - offset))
        let consumed: Int = try autoreleasepool {
            if input.framePosition != offset { input.framePosition = offset }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
                throw Failure("Audio allocation failed")
            }
            try input.read(into: buffer, frameCount: count)
            guard buffer.frameLength == count, let channel = buffer.floatChannelData else {
                throw Failure("Incomplete WAV data")
            }
            let audio = Array(UnsafeBufferPointer(start: channel[0], count: Int(count)))
            try require(audio.allSatisfy { $0.isFinite }, "Nonfinite sample")
            let n = length - offset > 560000 ? quietCut(audio) : audio.count
            try emit(Job(index: index, window: window, offset: offset,
                         audio: n == audio.count ? audio : Array(audio.prefix(n))))
            return n
        }
        offset += Int64(consumed)
        window += 1
    }
}

@main private enum Nano {
    static func run(_ args: [String]) throws {
        guard args.count >= 4, let mode = NanoRuntime.Mode(rawValue: args[1]) else {
            throw Failure("Usage: nano original|single|batch LANGUAGE INPUT.wav [INPUT.wav ...]")
        }
        let root = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let session = try NanoRuntime(root: root, mode: mode, language: args[2])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let limit = session.width == 1 ? 1 : session.width * 4
        var jobs = [Job]()
        func flush() throws {
            guard !jobs.isEmpty else { return }
            try autoreleasepool {
                let results = try session.transcribe(jobs.map(\.audio))
                for (job, value) in zip(jobs, results) { try job.write(value, encoder: encoder) }
                jobs.removeAll(keepingCapacity: true)
            }
        }
        for (index, path) in args.dropFirst(3).enumerated() {
            try read(URL(fileURLWithPath: path), index: index) { job in
                jobs.append(job)
                if jobs.count == limit { try flush() }
            }
        }
        try flush()
    }

    static func main() {
        do { try run(CommandLine.arguments) }
        catch {
            let message = (error as? Failure)?.description ?? (error as? ExampleError)?.description
                ?? "Could not open audio or run the model"
            FileHandle.standardError.write(Data(("nano: " + message + "\n").utf8))
            exit(1)
        }
    }
}
