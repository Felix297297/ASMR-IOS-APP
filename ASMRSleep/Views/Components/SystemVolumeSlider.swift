import SwiftUI
import MediaPlayer
import AVFoundation

/// Sleek Apple Music-style system volume slider wired to iOS hardware volume via MPVolumeView.
struct SystemVolumeSlider: View {
    @State private var volume: Double = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var isDragging: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.65))

            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let progress = min(max(volume, 0), 1)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(height: isDragging ? 8 : 5)

                    Capsule()
                        .fill(.white.opacity(0.9))
                        .frame(width: width * progress, height: isDragging ? 8 : 5)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            let ratio = min(max(value.location.x / width, 0), 1)
                            volume = ratio
                            SystemVolumeController.shared.setVolume(Float(ratio))
                        }
                        .onEnded { _ in
                            isDragging = false
                        }
                )
            }
            .frame(height: 28)

            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.65))
        }
        .background(
            HiddenSystemVolumeView()
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
        )
        .onReceive(SystemVolumeController.shared.$currentVolume) { newVol in
            if !isDragging {
                volume = Double(newVol)
            }
        }
    }
}

final class SystemVolumeController: NSObject, ObservableObject {
    static let shared = SystemVolumeController()

    @Published var currentVolume: Float = AVAudioSession.sharedInstance().outputVolume
    weak var volumeSlider: UISlider?
    private var observation: NSKeyValueObservation?

    private override init() {
        super.init()
        let session = AVAudioSession.sharedInstance()
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            if let val = change.newValue {
                DispatchQueue.main.async {
                    self?.currentVolume = val
                }
            }
        }
    }

    func setVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        DispatchQueue.main.async {
            self.volumeSlider?.value = clamped
        }
    }
}

private struct HiddenSystemVolumeView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.showsRouteButton = false
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                SystemVolumeController.shared.volumeSlider = slider
                break
            }
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
