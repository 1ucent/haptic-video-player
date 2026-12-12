import Foundation
import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import CoreHaptics

/// Loads a video, analyzes its audio offline into amplitude + pitch envelopes,
/// and plays a matching Core Haptics pattern alongside the muted video.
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

    /// Envelope resolution (control points per second).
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
    private func buildHapticPattern(from url: URL) throws -> CHHapticPattern {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = file.length

        guard totalFrames > 0 else {
            throw NSError(domain: "HapticVideoPlayer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Video has no audio track"])
        }

        let duration = Double(totalFrames) / sampleRate
        let windowFrames = AVAudioFrameCount(max(Int(sampleRate / envelopeRate), 1))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames) else {
            throw NSError(domain: "HapticVideoPlayer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not create audio buffer"])
        }

        var intensities: [Float] = []
        var sharpnesses: [Float] = []
        intensities.reserveCapacity(Int(duration * envelopeRate) + 4)
        sharpnesses.reserveCapacity(Int(duration * envelopeRate) + 4)

        while file.framePosition < totalFrames {
            let remaining = totalFrames - file.framePosition
            let framesToRead = AVAudioFrameCount(min(Int64(windowFrames), remaining))
            try file.read(into: buffer, frameCount: framesToRead)
            let a = Self.analyze(buffer, sampleRate: sampleRate)
            intensities.append(min(max(a.rms * sensitivity, 0), 1))
            sharpnesses.append(a.sharpness)
        }

        if intensities.isEmpty {
            throw NSError(domain: "HapticVideoPlayer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read audio samples"])
        }

        return try Self.makePattern(intensities: intensities, sharpnesses: sharpnesses,
                                    duration: duration, rate: envelopeRate)
    }

    /// Returns RMS amplitude and a 0...1 sharpness that follows pitch:
    /// low tones → near 0 (slow/round vibration), high tones → near 1 (fast/sharp).
    private static func analyze(_ buffer: AVAudioPCMBuffer, sampleRate: Double) -> (rms: Float, sharpness: Float) {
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
        let sharpness = frequencyToSharpness(freqHz)

        return (rms, sharpness)
    }

    /// Maps a dominant frequency (Hz) to haptic sharpness on a log scale
    /// (60 Hz bass → 0, 6000 Hz treble → 1).
    private static func frequencyToSharpness(_ hz: Double) -> Float {
        let lo = 60.0, hi = 6000.0
        let clamped = min(max(hz, lo), hi)
        let t = (log(clamped) - log(lo)) / (log(hi) - log(lo))
        return Float(t)
    }
    private static func makePattern(intensities: [Float], sharpnesses: [Float],
                                    duration: TimeInterval, rate: Double) throws -> CHHapticPattern {
        let segmentDuration: TimeInterval = 30
        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0)
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5)

        var events: [CHHapticEvent] = []
        var curves: [CHHapticParameterCurve] = []

        var segmentStart: TimeInterval = 0
        while segmentStart < duration {
            let segmentEnd = min(segmentStart + segmentDuration, duration)
            let eventDuration = max(segmentEnd - segmentStart, 0.01)

            let event = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [intensityParam, sharpnessParam],
                relativeTime: segmentStart,
                duration: eventDuration
            )
            events.append(event)

            let startIndex = Int(segmentStart * rate)
            let endIndex = min(Int(segmentEnd * rate) + 1, intensities.count)

            let intensityPoints = Self.controlPoints(intensities, startIndex: startIndex, endIndex: endIndex,
                                                     rate: rate, segmentStart: segmentStart, eventDuration: eventDuration)
            let sharpnessPoints = Self.controlPoints(sharpnesses, startIndex: startIndex, endIndex: endIndex,
                                                     rate: rate, segmentStart: segmentStart, eventDuration: eventDuration)

            curves.append(CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                                                 controlPoints: intensityPoints,
                                                 relativeTime: segmentStart))
            curves.append(CHHapticParameterCurve(parameterID: .hapticSharpnessControl,
                                                 controlPoints: sharpnessPoints,
                                                 relativeTime: segmentStart))

            segmentStart = segmentEnd
        }

        return try CHHapticPattern(events: events, parameterCurves: curves)
    }

    private static func controlPoints(_ values: [Float], startIndex: Int, endIndex: Int,
                                      rate: Double, segmentStart: TimeInterval, eventDuration: TimeInterval) -> [CHHapticParameterCurve.ControlPoint] {
        var points: [CHHapticParameterCurve.ControlPoint] = []
        if endIndex > startIndex {
            for i in startIndex..<endIndex {
                let t = min(Double(i) / rate - segmentStart, eventDuration)
                points.append(CHHapticParameterCurve.ControlPoint(relativeTime: t, value: values[i]))
            }
        }
        if points.count < 2 {
            let v = points.last?.value ?? 0
            points = [
                CHHapticParameterCurve.ControlPoint(relativeTime: 0, value: v),
                CHHapticParameterCurve.ControlPoint(relativeTime: eventDuration, value: v)
            ]
        }
        return points
    }
}
