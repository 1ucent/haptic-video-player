import SwiftUI
import PhotosUI
import AVKit

struct ContentView: View {
    @StateObject private var controller = HapticVideoController()
    @State private var selectedItem: PhotosPickerItem?
    @State private var sensitivity: Double = 3.0
    @State private var hapticsEnabled = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VideoPlayer(player: controller.videoPlayer)
                        .frame(height: 240)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            if !controller.isLoaded {
                                Text("No video loaded")
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        .padding(.horizontal)

                    Text(controller.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 24) {
                        PhotosPicker(selection: $selectedItem, matching: .videos) {
                            Label("Choose Video", systemImage: "photo.on.rectangle")
                                .padding(.vertical, 8)
                        }
                        .onChange(of: selectedItem) { _, newItem in
                            guard let newItem else { return }
                            selectedItem = nil
                            Task { await controller.load(item: newItem) }
                        }

                        Button {
                            controller.togglePlayback()
                        } label: {
                            Image(systemName: controller.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 44))
                        }
                        .disabled(!controller.isLoaded)
                    }

                    Toggle("Haptic playback", isOn: $hapticsEnabled)
                        .onChange(of: hapticsEnabled) { _, on in
                            controller.setHapticsEnabled(on)
                        }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Sensitivity")
                            Spacer()
                            Text(String(format: "%.1f×", sensitivity))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $sensitivity, in: 0.5...10.0, step: 0.1)
                            .onChange(of: sensitivity) { _, v in
                                controller.sensitivity = Float(v)
                            }
                    }
                    .padding(.horizontal)

                    if !controller.hapticsAvailable {
                        Text("Haptics are not available on this device. Use a physical iPhone with a Taptic Engine — the Simulator does not vibrate.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.vertical)
            }
            .navigationTitle("Haptic Video")
        }
        .onAppear { controller.setup() }
    }
}
