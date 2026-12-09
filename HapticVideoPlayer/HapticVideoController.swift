import Foundation
import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import os

/// Coordinates video playback, silent audio analysis, and real-time haptics.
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

    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioFile: AVAudioFile?

    private struct HapticState {
        var intensity: Float = 0
        var sharpness: Float = 0.5
    }
    private let state = OSAllocatedUnfairLock(initialState: HapticState())

    private var updateTimer: Timer?
    private var hapticSegmentStartedAt: Date?
    private var endObserver: NSObjectProtocol?

    private let releaseFactor: Float = 0.9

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
            let file = try AVAudioFile(forReading: url)
            guard file.length > 0 else {
                statusText = "This video has no audio track"
                return
            }
            audioFile = file
            prepareAudioEngine(for: file)
            haptics.prepare()
            hapticsAvailable = haptics.isAvailable
            isLoaded = true
            statusText = hapticsAvailable
                ? "Ready — haptics will mirror the audio"
                : "Ready — but haptics are not available on this device"
        } catch {
            statusText = "Could not read audio: \(error.localizedDescription)"
        }
    }

    // MARK: - Playback
    func togglePlayback() {
        isPlaying ? pause() : playFromStart()
    }

    func playFromStart() {
        guard isLoaded, let file = audioFile, let player = audioPlayerNode, let engine = audioEngine else {
            return
        }

        try? AVAudioSession.sharedInstance().setActive(true)

        player.stop()
        player.scheduleFile(file, at: nil)
        if !engine.isRunning {
            try? engine.start()
        }
        player.play()

        videoPlayer.seek(to: .zero)
        videoPlayer.play()

        if hapticsEnabled {
            haptics.startContinuousHaptic()
            hapticSegmentStartedAt = Date()
        }
        startUpdateTimer()
        isPlaying = true
    }

    func pause() {
        videoPlayer.pause()
        audioPlayerNode?.pause()
        haptics.stopContinuousHaptic()
        stopUpdateTimer()
        isPlaying = false
    }

    func stopPlayback() {
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        videoPlayer.pause()
        audioPlayerNode?.stop()
        audioEngine?.stop()
        haptics.stopContinuousHaptic()
        stopUpdateTimer()
        isPlaying = false
        isLoaded = false
    }

    func setHapticsEnabled(_ on: Bool) {
        hapticsEnabled = on
        if on {
            if isPlaying {
                haptics.startContinuousHaptic()
                hapticSegmentStartedAt = Date()
            }
        } else {
            haptics.stopContinuousHaptic()
        }
    }

    private func handlePlaybackEnded() {
        isPlaying = false
        audioPlayerNode?.stop()
        haptics.stopContinuousHaptic()
        stopUpdateTimer()
    }
    // MARK: - Audio engine
    private func prepareAudioEngine(for file: AVAudioFile) {
        audioEngine?.stop()
        audioEngine = nil
        audioPlayerNode = nil

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        let format = file.processingFormat
        engine.connect(player, to: engine.mainMixerNode, format: format)
        // Silence the speaker — the user wants the audio felt, not heard.
        engine.mainMixerNode.outputVolume = 0

        player.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }

        engine.prepare()
        audioEngine = engine
        audioPlayerNode = player
    }

    // MARK: - Amplitude analysis (runs on the audio render thread)
    private func process(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameLength = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameLength > 0, channelCount > 0 else { return }

        var sumSquares: Float = 0
        var highSum: Float = 0

        for ch in 0..<channelCount {
            let samples = channelData[ch]
            var prev = samples[0]
            for i in 0..<frameLength {
                let s = samples[i]
                sumSquares += s * s
                if i > 0 {
                    let d = s - prev
                    highSum += d * d
                    prev = s
                }
            }
        }

        let totalCount = Float(frameLength * channelCount)
        let rms = sqrt(sumSquares / totalCount)
        let highCount = max(Float((frameLength - 1) * channelCount), 1)
        let highRms = sqrt(highSum / highCount)

        let gain = sensitivity
        let release = releaseFactor
        let target = min(max(rms * gain, 0), 1)
        let sharpness = min(max(highRms / (rms + 0.0001) * 2.0, 0), 1)

        state.withLock { s in
            if target > s.intensity {
                s.intensity = target
            } else {
                s.intensity = max(target, s.intensity * release)
            }
            s.sharpness = sharpness
        }
    }

    // MARK: - Timer → Core Haptics
    private func startUpdateTimer() {
        stopUpdateTimer()
        hapticSegmentStartedAt = Date()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }

            // Restart the continuous haptic before each segment expires.
            if let startedAt = self.hapticSegmentStartedAt,
               Date().timeIntervalSince(startedAt) >= 28 {
                if self.isPlaying && self.hapticsEnabled {
                    self.haptics.startContinuousHaptic()
                }
                self.hapticSegmentStartedAt = Date()
            }

            let s = self.state.withLock { $0 }
            self.haptics.update(intensity: s.intensity, sharpness: s.sharpness)
        }
    }

    private func stopUpdateTimer() {
        updateTimer?.invalidate()
        updateTimer = nil
        hapticSegmentStartedAt = nil
    }
}
