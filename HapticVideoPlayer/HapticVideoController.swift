import Foundation
import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import CoreHaptics

/// Loads a video, analyzes its audio offline, and plays a matching Core Haptics
/// pattern of rapid "tap" transients alongside the muted video. Tap rate follows
/// pitch (higher tone → faster taps), intensity follows loudness, sharpness is max.
final class HapticVideoController: NSObject, ObservableObject {

    @Published private(set) var isLoaded = false
    @Published private(set) var isPlaying = false
    @Published private(set) var hapticsAvailable = false
    @Published private(set) var statusText = "Choose a video to begin"

    let videoPlayer = AVPlayer()
    let haptics = HapticEngine()

    /// Scales the measured audio amplitude into haptic intensity.
    var sensitivity: Float = 3.0
    private var hapticsEnabled = true

    private var hapticPattern: CHHapticPattern?
    private var endObserver: NSObjectProtocol?

    /// Analysis resolution (windows per second).
    private let envelopeRate: Double = 20

    // MARK: - Lifecycle
    func setup() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            statusText = "Audio session error: \(error.localizedDescription)"
        }
        haptics.prepare()
        hapticsAvailable = haptics.isAvailable

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.haptics.prepare()
        }
    }

    // MARK: - Loading
    func load(item: PhotosPickerItem) async {
        do {
            guard let movie = try await item.loadTransferable(type: Movie.self) else {
                await MainActor.run { self.statusText = "Could not read the selected video" }
                return
            }
            await MainActor.run { self.load(url: movie.url) }
        } catch {
            await MainActor.run { self.statusText = "Failed to load video: \(error.localizedDescription)" }
        }
    }

    @MainActor
    func load(url: URL) {
        stopPlayback()

        let item = AVPlayerItem(url: url)
        videoPlayer.replaceCurrentItem(with: item)
        videoPlayer.isMuted = true

        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.handlePlaybackEnded()
        }

        do {
            let pattern = try buildHapticPattern(from: url)
            hapticPattern = pattern
            haptics.prepare()
            hapticsAvailable = haptics.isAvailable
            isLoaded = true
            statusText = hapticsAvailable
                ? "Ready — haptics will mirror the audio"
                : "Ready — but haptics are not available on this device"
        } catch {
            hapticPattern = nil
            isLoaded = false
            statusText = "Could not analyze audio: \(error.localizedDescription)"
        }
    }

    // MARK: - Playback
    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard isLoaded else { return }
        try? AVAudioSession.sharedInstance().setActive(true)

        if hapticsEnabled, let pattern = hapticPattern {
            haptics.play(pattern: pattern)
        }

        videoPlayer.seek(to: .zero)
        videoPlayer.play()
        isPlaying = true
    }

    func pause() {
        videoPlayer.pause()
        haptics.stop()
        isPlaying = false
    }

    func stopPlayback() {
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        videoPlayer.pause()
        haptics.stop()
        isPlaying = false
        isLoaded = false
    }

    func setHapticsEnabled(_ on: Bool) {
        hapticsEnabled = on
        if !on {
            haptics.stop()
        }
    }

    private func handlePlaybackEnded() {
        videoPlayer.seek(to: .zero)
        haptics.stop()
        isPlaying = false
    }
    // MARK: - Audio analysis

    private struct Pulse {
        let time: TimeInterval
        let intensity: Float
    }

    private func buildHapticPattern(from url: URL) throws -> CHHapticPattern {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = file.length

        guard totalFrames > 0 else {
            throw NSError(domain: "HapticVideoPlayer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Video has no audio track"])
        }

        let windowFrames = AVAudioFrameCount(max(Int(sampleRate / envelopeRate), 1))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames) else {
            throw NSError(domain: "HapticVideoPlayer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create audio buffer"])
        }

        var pulses: [Pulse] = []
        var windowIndex = 0

        while file.framePosition < totalFrames {
            let remaining = totalFrames - file.framePosition
            let framesToRead = AVAudioFrameCount(min(Int64(windowFrames), remaining))
            try file.read(into: buffer, frameCount: framesToRead)
            let a = Self.analyze(buffer, sampleRate: sampleRate)

            let intensity = min(max(a.rms * sensitivity, 0), 1)
            if intensity > 0.03 {
                let rate = Self.frequencyToPulseRate(a.freqHz)
                let windowStart = Double(windowIndex) / envelopeRate
                let windowDuration = 1.0 / envelopeRate
                let pulseCount = max(1, Int((rate * windowDuration).rounded()))
                for j in 0..<pulseCount {
                    let t = windowStart + (Double(j) + 0.5) * windowDuration / Double(pulseCount)
                    pulses.append(Pulse(time: t, intensity: intensity))
                }
            }
            windowIndex += 1
        }

        guard !pulses.isEmpty else {
            throw NSError(domain: "HapticVideoPlayer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read audio samples"])
        }

        return try Self.makePattern(pulses: pulses)
    }

    /// Returns RMS amplitude and the estimated dominant frequency (Hz).
    private static func analyze(_ buffer: AVAudioPCMBuffer, sampleRate: Double) -> (rms: Float, freqHz: Double) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 1 else { return (0, 0) }
        let channelCount = Int(buffer.format.channelCount)

        var sumSquares: Double = 0
        var diffSquares: Double = 0

        if let data = buffer.floatChannelData {
            for ch in 0..<channelCount {
                let samples = data[ch]
                var prev = Double(samples[0])
                for i in 0..<frameLength {
                    let s = Double(samples[i])
                    sumSquares += s * s
                    if i > 0 {
                        let d = s - prev
                        diffSquares += d * d
                        prev = s
                    }
                }
            }
        } else if let data = buffer.int16ChannelData {
            for ch in 0..<channelCount {
                let samples = data[ch]
                var prev = Double(samples[0]) / 32768.0
                for i in 0..<frameLength {
                    let s = Double(samples[i]) / 32768.0
                    sumSquares += s * s
                    if i > 0 {
                        let d = s - prev
                        diffSquares += d * d
                        prev = s
                    }
                }
            }
        } else if let data = buffer.int32ChannelData {
            for ch in 0..<channelCount {
                let samples = data[ch]
                var prev = Double(samples[0]) / 2147483648.0
                for i in 0..<frameLength {
                    let s = Double(samples[i]) / 2147483648.0
                    sumSquares += s * s
                    if i > 0 {
                        let d = s - prev
                        diffSquares += d * d
                        prev = s
                    }
                }
            }
        } else {
            return (0, 0)
        }

        let count = Double(frameLength * channelCount)
        let rms = Float(sqrt(sumSquares / count))

        // brightness ≈ sin(π·f/fs) for a pure tone → estimate dominant frequency
        let brightness = sqrt(diffSquares / max(sumSquares * 4.0, 1e-12))
        let freqHz = asin(min(max(brightness, 0), 1)) * sampleRate / .pi

        return (rms, freqHz)
    }

    /// Maps a dominant frequency (Hz) to a tap rate (Hz), on a log scale.
    /// The Taptic Engine can't fire faster than ~60 distinct taps/sec, so we
    /// cap there: 60 Hz bass → ~15 taps/sec, 6000 Hz treble → ~60 taps/sec.
    private static func frequencyToPulseRate(_ hz: Double) -> Double {
        let lo = 60.0, hi = 6000.0
        let clamped = min(max(hz, lo), hi)
        let t = (log(clamped) - log(lo)) / (log(hi) - log(lo))
        return 15.0 + t * (60.0 - 15.0)
    }
    private static func makePattern(pulses: [Pulse]) throws -> CHHapticPattern {
        let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 1.0)
        var events: [CHHapticEvent] = []
        events.reserveCapacity(pulses.count)
        for p in pulses {
            let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: p.intensity)
            events.append(CHHapticEvent(eventType: .hapticTransient,
                                        parameters: [intensity, sharpness],
                                        relativeTime: p.time,
                                        duration: 0.02))
        }
        return try CHHapticPattern(events: events, parameters: [])
    }
}
