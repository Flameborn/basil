import AVFoundation
import Foundation

/// The "Sparkle" progress sound (user's choice, 2026-12-06): NVDA's audio progress bars made
/// gentle. A tiny glassy tone with a touch of airy noise, 70 ms, pitched from 1200 Hz at 0 percent
/// up two octaves at 100 percent (NVDA goes from 110 Hz up four octaves with a plain beep).
public enum ProgressSparkle {
    public static let sampleRate = 44_100.0
    public static let duration = 0.07

    /// The pitch of the tone at `percent` (0 to 100).
    public static func frequency(percent: Int) -> Double {
        1200 * pow(2, Double(min(max(percent, 0), 100)) / 50)
    }

    /// Mono samples of the sound at `percent`. The noise is seeded by the percentage, so the
    /// same step always sounds the same.
    public static func samples(percent: Int) -> [Float] {
        let n = Int(duration * sampleRate)
        let f = frequency(percent: percent)
        let tone = (0..<n).map { i in
            sin(2 * .pi * f * Double(i) / sampleRate) * envelope(i, count: n, attack: 0.002, decay: 0.018)
        }
        // White noise through a one-pole high-pass at 6 kHz: only the "air".
        var seed = UInt64(percent &+ 1) &* 0x9E37_79B9_7F4A_7C15
        let rc = 1 / (2 * .pi * 6000.0), dt = 1 / sampleRate, a = rc / (rc + dt)
        var previousIn = 0.0, previousOut = 0.0
        var air = [Double](repeating: 0, count: n)
        for i in 0..<n {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let white = Double(seed >> 11) / Double(1 << 53) * 2 - 1
            previousOut = a * (previousOut + white - previousIn)
            previousIn = white
            air[i] = previousOut * envelope(i, count: n, attack: 0.001, decay: 0.012)
        }
        let tonePeak = tone.map(abs).max() ?? 1, airPeak = air.map(abs).max() ?? 1
        let toneLevel = decibels(-25) / max(tonePeak, 1e-9), airLevel = decibels(-31) / max(airPeak, 1e-9)
        return (0..<n).map { Float(tone[$0] * toneLevel + air[$0] * airLevel) }
    }

    static func decibels(_ value: Double) -> Double { pow(10, value / 20) }

    /// A quick rise, an exponential fall and a 5 ms fade to silence at the end (no click).
    static func envelope(_ i: Int, count: Int, attack: Double, decay: Double) -> Double {
        let t = Double(i) / sampleRate
        var e = min(1, t / attack) * exp(-max(0, t - attack) / decay)
        let fade = Int(0.005 * sampleRate)
        if i >= count - fade { e *= Double(count - 1 - i) / Double(fade) }
        return e
    }
}

/// When a progress sound plays: on every change of the whole percentage of the running item
/// (like NVDA), not for an item's first report of 0 percent, never without a fraction.
public struct ProgressSoundSteps: Sendable {
    private var item: UUID?
    private var last: Int?

    public init() {}

    /// The percentage to sound for this report, or nil for none.
    public mutating func percent(for item: UUID, fraction: Double?) -> Int? {
        guard let fraction, fraction.isFinite else { return nil }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
        if self.item != item {
            self.item = item
            last = percent
            return percent > 0 ? percent : nil
        }
        guard percent != last else { return nil }
        last = percent
        return percent
    }
}

/// Plays `ProgressSparkle` for the running queue item's progress. The audio engine runs only
/// while sounds play and stops after two quiet seconds.
@MainActor
public final class ProgressSoundPlayer {
    private var steps = ProgressSoundSteps()
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var buffers: [Int: AVAudioPCMBuffer] = [:]
    private var stopTask: Task<Void, Never>?
    private let format = AVAudioFormat(standardFormatWithSampleRate: ProgressSparkle.sampleRate, channels: 1)!

    public init() {}

    /// A progress report of `item`; plays a sound when the whole percentage changed.
    public func progress(of item: UUID, fraction: Double?) {
        guard let percent = steps.percent(for: item, fraction: fraction) else { return }
        play(percent: percent)
    }

    public func play(percent: Int) {
        guard let node = startedNode(), let buffer = buffer(for: percent) else { return }
        node.scheduleBuffer(buffer, completionHandler: nil)
        if !node.isPlaying { node.play() }
        stopTask?.cancel()
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    private func startedNode() -> AVAudioPlayerNode? {
        if let engine, engine.isRunning, let node { return node }
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return nil }
        self.engine = engine
        self.node = node
        return node
    }

    private func stop() {
        node?.stop()
        engine?.stop()
        engine = nil
        node = nil
    }

    private func buffer(for percent: Int) -> AVAudioPCMBuffer? {
        if let buffer = buffers[percent] { return buffer }
        let samples = ProgressSparkle.samples(percent: percent)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        buffers[percent] = buffer
        return buffer
    }
}
