import SwiftUI
import AVFoundation
import UIKit

/// Hardware-accelerated AVPlayerLayer view that cleanly detaches when app enters background
/// so iOS never pauses background ASMR sleep audio when the screen is locked.
struct SyncedVideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    let isDetached: Bool
    var videoGravity: AVLayerVideoGravity = .resizeAspect

    func makeUIView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = videoGravity
        view.playerLayer.player = isDetached ? nil : player
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        uiView.playerLayer.videoGravity = videoGravity
        if isDetached {
            if uiView.playerLayer.player != nil {
                uiView.playerLayer.player = nil
            }
        } else {
            if uiView.playerLayer.player !== player {
                uiView.playerLayer.player = player
                uiView.playerLayer.setNeedsDisplay()
            }
        }
    }

    final class PlayerLayerHostView: UIView {
        override class var layerClass: AnyClass {
            AVPlayerLayer.self
        }

        var playerLayer: AVPlayerLayer {
            layer as! AVPlayerLayer
        }
    }
}

/// Fullscreen landscape/portrait subtitle video player with minimal sleep-friendly tap overlay.
struct FullscreenVideoPlayerView: View {
    @ObservedObject var engine: AudioVideoSyncEngine
    let onClose: () -> Void

    @State private var showControls: Bool = true
    @State private var hideWorkItem: DispatchWorkItem?
    @State private var dragSeekTime: Double = 0
    @State private var isDraggingSeek: Bool = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SyncedVideoLayerView(
                player: engine.activeVideoPlayer,
                isDetached: engine.isAppInBackground,
                videoGravity: .resizeAspect
            )
            .ignoresSafeArea()

            // Tap surface to toggle minimal controls
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        showControls.toggle()
                    }
                    if showControls {
                        scheduleAutoHide()
                    }
                }

            if showControls {
                controlsOverlay
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .onAppear {
            OrientationManager.shared.setAllowedOrientations(
                [.landscapeLeft, .landscapeRight, .portrait],
                preferred: .landscapeRight
            )
            scheduleAutoHide()
        }
        .onDisappear {
            hideWorkItem?.cancel()
            OrientationManager.shared.setAllowedOrientations(
                [.portrait, .landscapeLeft, .landscapeRight],
                preferred: .portrait
            )
        }
    }

    private var controlsOverlay: some View {
        VStack {
            // Top bar
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.currentTrack?.title ?? "")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let variant = engine.selectedVideoVariant {
                        Text("\(variant.displayLabel) · \(engine.activeAudioSource.shortBadge)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }

                Spacer()

                // Quick video variant switcher in fullscreen
                if let track = engine.currentTrack, let work = engine.currentWork {
                    let variants = track.videoVariants.isEmpty ? work.allVideos : track.videoVariants
                    if variants.count > 1 {
                        Menu {
                            ForEach(variants) { variant in
                                Button {
                                    engine.selectVideoVariant(variant)
                                    scheduleAutoHide()
                                } label: {
                                    if engine.selectedVideoVariant?.id == variant.id {
                                        Label(variant.displayLabel, systemImage: "checkmark")
                                    } else {
                                        Text(variant.displayLabel)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "captions.bubble.fill")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                }

                Button {
                    onClose()
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)

            Spacer()

            // Center transport buttons matching Image 1 (|<  ↺5  ▶/⏸  ↻5  >|)
            HStack(spacing: 32) {
                Button {
                    engine.previousTrack()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white)
                }

                Button {
                    engine.skipBackward(seconds: 5)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "gobackward.5")
                        .font(.system(size: 28))
                        .foregroundStyle(.white)
                }

                Button {
                    engine.togglePlayPause()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Button {
                    engine.skipForward(seconds: 5)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "goforward.5")
                        .font(.system(size: 28))
                        .foregroundStyle(.white)
                }

                Button {
                    engine.nextTrack(userInitiated: true)
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.white)
                }
            }

            Spacer()

            // Bottom progress scrubber
            VStack(spacing: 6) {
                let displayTime = isDraggingSeek ? dragSeekTime : engine.currentTime
                let maxDur = max(engine.duration, 1)

                Slider(
                    value: Binding(
                        get: { min(displayTime, maxDur) },
                        set: { newVal in
                            dragSeekTime = newVal
                            isDraggingSeek = true
                            engine.isSeeking = true
                        }
                    ),
                    in: 0...maxDur,
                    onEditingChanged: { editing in
                        if !editing {
                            engine.seek(to: dragSeekTime)
                            isDraggingSeek = false
                            engine.isSeeking = false
                            scheduleAutoHide()
                        } else {
                            hideWorkItem?.cancel()
                        }
                    }
                )
                .tint(.white)

                HStack {
                    Text(TimeFormatterHelper.format(displayTime))
                    Spacer()
                    Text(TimeFormatterHelper.formatRemaining(current: displayTime, total: engine.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 20)
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.6), .clear, .black.opacity(0.65)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
    }

    private func scheduleAutoHide() {
        hideWorkItem?.cancel()
        let task = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.25)) {
                showControls = false
            }
        }
        hideWorkItem = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: task)
    }
}
