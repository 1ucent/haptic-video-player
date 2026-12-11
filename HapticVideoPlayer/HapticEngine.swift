import Foundation
import CoreHaptics
import AVFoundation

/// Wraps Core Haptics and plays a pre-built haptic pattern created offline
/// from the video's audio envelope. No real-time audio tap is used.
final class HapticEngine: ObservableObject {

    @Published private(set) var isAvailable = false

    private var engine: CHHapticEngine?
    private var player: CHHapticPatternPlayer?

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

    func play(pattern: CHHapticPattern) {
        guard let engine else { return }
        stop()

        do {
            // The engine may have auto-shut down since it was prepared.
            try engine.start()
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
            self.player = player
        } catch {
            print("Haptic play error: \(error)")
        }
    }

    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }
}
