import SwiftUI

/// Album art, falling back to the player's app icon, then a placeholder.
/// Always exactly the size it's given: covers that aren't square (Spotify now sends
/// some wide ones) are centre-cropped instead of spilling out of the frame.
struct ArtworkView: View {
    let artwork: NSImage?
    let fallback: NSImage?
    let cornerRadius: CGFloat

    var body: some View {
        ZStack {
            if let artwork {
                Color.clear.overlay {
                    Image(nsImage: artwork).resizable().aspectRatio(contentMode: .fill)
                }
                .clipped()
            } else if let fallback {
                Image(nsImage: fallback).resizable().aspectRatio(contentMode: .fit).padding(4)
            } else {
                Color.white.opacity(0.08)
                Image(systemName: "music.note").foregroundStyle(.white.opacity(0.4))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
