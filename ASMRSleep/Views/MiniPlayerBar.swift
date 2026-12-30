import SwiftUI

/// Image 2-inspired floating Liquid-Glass capsule Mini-Player bar (Dark Mode, subtly cover-tinted).
struct MiniPlayerBar: View {
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    let onTapExpand: () -> Void

    var body: some View {
        if let work = engine.currentWork, let track = engine.currentTrack {
            HStack(spacing: 12) {
                CoverImageView(
                    url: work.coverImageURL,
                    cornerRadius: 8,
                    aspectRatio: 4.0 / 3.0,
                    maxPixelSize: 180
                )
                .frame(width: 48)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(work.circleName)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                // Play / Pause
                Button {
                    engine.togglePlayPause()
                } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Next Track
                Button {
                    engine.nextTrack(userInitiated: true)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .padding(.vertical, 9)
            .background {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule()
                            .fill(engine.ambientPalette.top.opacity(0.32))
                    )
                    .overlay(
                        Capsule()
                            .fill(Color.black.opacity(0.24))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.32),
                                        Color.white.opacity(0.08)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
            }
            .shadow(color: .black.opacity(0.45), radius: 16, x: 0, y: 8)
            .contentShape(Capsule())
            .onTapGesture {
                onTapExpand()
            }
            .padding(.horizontal, 16)
        }
    }
}
