import AVFoundation
import Foundation
import Providers

struct Signal {
    static let sampleRate = 24_000
    static let bytesPerSecond = 2 * sampleRate
    static let gapFrames = sampleRate / 2
    static let firstClause = "Please open a blank browser tab."
    static let secondClause = "Then tell me what time it is."

    let leadIn = Data(count: 2 * sampleRate / 4)
    let first: Data
    let gap = Data(count: 2 * gapFrames)
    let second: Data
    let tail = Data(count: 4 * bytesPerSecond)

    // Segment boundaries are also the exact sample markers. Chunks never straddle them.
    var segments: [Data] { [leadIn, first, gap, second, tail] }

    @MainActor
    static func render() async throws -> Signal {
        try await Signal(first: SpeechRenderer().render(firstClause), second: SpeechRenderer().render(secondClause))
    }
}

@MainActor
final class SpeechRenderer {
    private let synthesizer = AVSpeechSynthesizer()

    func render(_ text: String) async throws -> Data {
        try await render(text, wordRanges: []).pcm
    }

    static let defaultPace = AVSpeechUtteranceDefaultSpeechRate

    func render(_ text: String, wordRanges: [NSRange], pace: Float? = nil) async throws -> RenderedSpeech {
        let utterance = AVSpeechUtterance(string: text)
        guard let voice = AVSpeechSynthesisVoice(language: "en-US") else { throw AudioFailure.voiceUnavailable }
        utterance.voice = voice
        if let pace { utterance.rate = pace }
        let renderer = PCMCollector(wordRanges: wordRanges)
        let (result, out) = AsyncThrowingStream<RenderedSpeech, Error>.makeStream()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            out.finish(throwing: AudioFailure.synthesisTimeout)
        }
        defer {
            timeout.cancel()
            synthesizer.stopSpeaking(at: .immediate)
        }

        let bufferCallback: AVSpeechSynthesizer.BufferCallback = { buffer in
            do {
                guard let pcm = buffer as? AVAudioPCMBuffer else { throw AudioFailure.format }
                if pcm.frameLength == 0 {
                    out.yield(try renderer.trimmed())
                    out.finish()
                } else {
                    try renderer.append(pcm)
                }
            } catch {
                out.finish(throwing: error)
            }
        }
        if wordRanges.isEmpty {
            synthesizer.write(utterance, toBufferCallback: bufferCallback)
        } else {
            synthesizer.write(utterance, toBufferCallback: bufferCallback, toMarkerCallback: { markers in
                renderer.record(markers)
            })
        }
        for try await data in result { return data }
        throw AudioFailure.format
    }
}

struct RenderedSpeech: Sendable {
    let pcm: Data
    /// Byte offsets in the trimmed 24 kHz PCM where the requested words begin.
    let wordOnsets: [Int]
}

enum AudioFailure: String, Error {
    case voiceUnavailable, synthesisTimeout, format, silentSpeech, duplicateStart, missingWordMarkers
}

/// Synthesis delivers serial buffers. Convert each to native little-endian PCM16 and hold it in memory.
private final class PCMCollector: @unchecked Sendable {
    private var samples: [Int16] = []
    private var converter: AVAudioConverter?
    private var sourceFrames = 0
    private let wordRanges: [NSRange]
    private let markerLock = NSLock()
    private var markerBytes: [NSRange: Set<Int>] = [:]

    init(wordRanges: [NSRange]) { self.wordRanges = wordRanges }

    func record(_ markers: [AVSpeechSynthesisMarker]) {
        markerLock.withLock {
            for marker in markers where marker.mark == .word && wordRanges.contains(marker.textRange) {
                markerBytes[marker.textRange, default: []].insert(marker.byteSampleOffset)
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        if converter == nil {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Signal.sampleRate),
                                             channels: 1, interleaved: true) else { throw AudioFailure.format }
            converter = AVAudioConverter(from: buffer.format, to: format)
            // The connected take maps source-frame markers onto one continuous resampled timeline.
            if !wordRanges.isEmpty { converter?.primeMethod = .none }
        }
        guard let converter, converter.inputFormat == buffer.format else { throw AudioFailure.format }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Double(Signal.sampleRate) / buffer.format.sampleRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity),
              let channel = output.int16ChannelData?[0] else { throw AudioFailure.format }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return buffer
        }
        guard status != .error else { throw AudioFailure.format }
        sourceFrames += Int(buffer.frameLength)
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    func trimmed() throws -> RenderedSpeech {
        // Trim leading and trailing synthesizer padding before inserting the exact silent interval.
        let audible: (Int16) -> Bool = { abs(Int($0)) > 300 }
        guard let first = samples.firstIndex(where: audible), let last = samples.lastIndex(where: audible) else {
            throw AudioFailure.silentSpeech
        }
        let pcm = samples[first...last].withUnsafeBytes { Data($0) }
        guard !wordRanges.isEmpty else { return RenderedSpeech(pcm: pcm, wordOnsets: []) }
        guard let format = converter?.inputFormat, format.channelCount == 1 else { throw AudioFailure.format }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { throw AudioFailure.format }
        let markers = markerLock.withLock { markerBytes }
        let onsets = try wordRanges.map { range in
            guard let offsets = markers[range], offsets.count == 1, let bytes = offsets.first,
                  bytes.isMultiple(of: bytesPerFrame), bytes / bytesPerFrame < sourceFrames
            else { throw AudioFailure.missingWordMarkers }
            let sourceFrame = bytes / bytesPerFrame
            let frame = Int((Double(sourceFrame) * Double(Signal.sampleRate) / format.sampleRate).rounded())
            guard frame > first, frame < last else { throw AudioFailure.missingWordMarkers }
            return (frame - first) * 2
        }
        guard zip(onsets, onsets.dropFirst()).allSatisfy({ $0 < $1 }) else { throw AudioFailure.missingWordMarkers }
        return RenderedSpeech(pcm: pcm, wordOnsets: onsets)
    }
}

/// One monotonic playback schedule and two bounded subscriptions over the very same frames.
final class PairedAudio: @unchecked Sendable {
    enum Side: Hashable { case live, baseline }

    struct Timing {
        let origin: ContinuousClock.Instant
        let firstEnd: ContinuousClock.Instant
        let secondStart: ContinuousClock.Instant
    }

    private let segments: [Data]
    private let firstEndBytes: Int
    private let secondStartBytes: Int
    private let paired: Bool
    private let lock = NSLock()
    private var subscribers: [Side: AsyncStream<Data>.Continuation] = [:]
    private var ready = false
    private var stopped = false
    private var player: Task<Void, Never>?
    private var markers: Timing?
    private var droppedCount = 0
    private var worstSlip: Duration = .zero

    convenience init(_ signal: Signal) {
        let firstEnd = signal.leadIn.count + signal.first.count
        self.init(segments: signal.segments, firstEndBytes: firstEnd,
                  secondStartBytes: firstEnd + signal.gap.count, paired: true)
    }

    init(segments: [Data], firstEndBytes: Int, secondStartBytes: Int, paired: Bool = false) {
        self.segments = segments
        self.firstEndBytes = firstEndBytes
        self.secondStartBytes = secondStartBytes
        self.paired = paired
    }

    static func duration(bytes: Int) -> Duration {
        .nanoseconds(Int64(bytes) * 1_000_000_000 / Int64(Signal.bytesPerSecond))
    }

    var expectedBytes: Int { segments.reduce(0) { $0 + $1.count } }
    var timing: Timing? { lock.withLock { markers } }
    var dropped: Int { lock.withLock { droppedCount } }
    var scheduleSlip: Duration { lock.withLock { worstSlip } }

    func source(_ side: Side) -> any AudioSource { Source(pair: self, side: side) }

    func baselineReady() {
        lock.withLock {
            ready = true
            startIfReady()
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            player?.cancel()
            subscribers.values.forEach { $0.finish() }
            subscribers.removeAll()
        }
    }

    private func stop(_ side: Side) {
        lock.withLock { subscribers.removeValue(forKey: side)?.finish() }
    }

    private func subscribe(_ side: Side) throws -> AsyncStream<Data> {
        try lock.withLock {
            guard !stopped, subscribers[side] == nil else { throw AudioFailure.duplicateStart }
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(16))
            subscribers[side] = continuation
            startIfReady()
            return stream
        }
    }

    private func startIfReady() {
        guard !stopped, ready, subscribers.count == (paired ? 2 : 1), player == nil else { return }
        player = Task { [weak self] in await self?.play() }
    }

    private func play() async {
        let origin = ContinuousClock.now
        let schedule = Timing(origin: origin, firstEnd: origin + Self.duration(bytes: firstEndBytes),
                              secondStart: origin + Self.duration(bytes: secondStartBytes))
        lock.withLock { markers = schedule }
        var bytes = 0
        for segment in segments {
            for start in stride(from: 0, to: segment.count, by: 960) {
                let frame = segment.subdata(in: start..<min(start + 960, segment.count))
                bytes += frame.count
                let deadline = origin + Self.duration(bytes: bytes)
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                lock.withLock {
                    worstSlip = max(worstSlip, deadline.duration(to: .now))
                    for continuation in subscribers.values {
                        if case .dropped = continuation.yield(frame) { droppedCount += 1 }
                    }
                }
            }
        }
        guard paired else { return }
        // Let both sockets finish sending the tail before closing Live.
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        // Live closes after the tail. Baseline must stay open until its caller aborts it.
        lock.withLock { subscribers[.live]?.finish() }
    }

    private final class Source: AudioSource, Sendable {
        let pair: PairedAudio
        let side: Side

        init(pair: PairedAudio, side: Side) {
            self.pair = pair
            self.side = side
        }

        func start() throws -> AsyncStream<Data> { try pair.subscribe(side) }
        func stop() { pair.stop(side) }
    }
}
