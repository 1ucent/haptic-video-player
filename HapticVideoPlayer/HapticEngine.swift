import Foundation
import CoreHaptics
import AVFoundation

/// Owns the Core Haptics engine and exposes a single, continuously-running
/// haptic event whose intensity/sharpness can be modulated in real time.
final class HapticEngine: ObservableObject {

    @Published private(set) var isAvailable = false

    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?

    /// Core Haptics limits the length of a single continuous event, so the
    /// controller restarts a fresh segment before this one expires. This keeps
    /// longer videos vibrating without interruption.
    private let segmentDuration: TimeInterval = 30

    func prepare() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
            isAvailable = false
            return
        }
        isAvailable = true
        guard engine == nil else { return }

        do {
            let engine = try CHHapticEngine(audioSession: AVAudioSession.sharedInstance())
            engine.isAutoShutdownEnabled = true
            engine.stoppedHandler = { _ in }
            engine.resetHandler = { [weak self] in
                try? self?.engine?.start()
            }
            try engine.start()
            self.engine = engine
        } catch {
            isAvailable = false
            print("Haptic engine error: \(error)")
        }
    }

    func startContinuousHaptic() {
        guard let engine else { return }
        stopContinuousHaptic()

        do {
            let event = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 0),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.4)
                ],
                relativeTime: 0,
                duration: segmentDuration
            )
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            self.player = player
        } catch {
            print("Haptic start error: \(error)")
        }
    }

    func stopContinuousHaptic() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }

    func update(intensity: Float, sharpness: Float) {
        guard let player else { return }
        let intensity = min(max(intensity, 0), 1)
        let sharpness = min(max(sharpness, 0), 1)
        let params = [
            CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
            CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness, relativeTime: 0)
        ]
        try? player.sendParameters(params, atTime: CHHapticTimeImmediate)
    }
}
