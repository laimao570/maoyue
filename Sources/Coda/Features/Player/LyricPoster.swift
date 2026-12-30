// SPDX-License-Identifier: AGPL-3.0-or-later
import SwiftUI

/// Lyric poster share (1.1.7): long-press a lyric line on the
/// player page to render a 3:4 poster — blurred/darkened cover,
/// the line in large type, title/artist, small Meowlody mark — and
/// share or save it through the system share sheet.
struct LyricPosterView: View {
    let line: String
    let translation: String?
    let title: String
    let artist: String
    let coverURL: URL?
    /// Already-loaded cover for the share render: ImageRenderer
    /// draws synchronously, so an async image that has not landed
    /// yet would share the placeholder instead of the cover the
    /// preview shows.
    var coverImage: PlatformImage?

    var body: some View {
        ZStack {
            Group {
                if let coverImage {
                    Image(platformImage: coverImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    CachedAsyncImage(url: coverURL)
                }
            }
            .frame(width: 540, height: 720)
            .blur(radius: 42)
            .overlay(Color.black.opacity(0.42))
            .clipped()
            VStack(alignment: .leading, spacing: 18) {
                Spacer()
                // Frosted-glass card template: lyric block on a translucent
                // card over the blurred cover. This is a static recipe, not
                // live glassEffect/material — ImageRenderer cannot sample a
                // backdrop, so live glass would share as a flat/blank card.
                VStack(alignment: .leading, spacing: 14) {
                    Text(line)
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.45), radius: 10, y: 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let translation, !translation.isEmpty, translation != line {
                        Text(translation)
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(26)
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(LinearGradient(
                            colors: [.white.opacity(0.20), .white.opacity(0.08)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [.white.opacity(0.45), .white.opacity(0.12)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing),
                                    lineWidth: 1)
                        }
                }
                .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
                Spacer()
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(artist)
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "music.note")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Meowlody")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    // Static frosted capsule, same ImageRenderer-safe
                    // recipe as the lyric card above.
                    .background(.white.opacity(0.18), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 0.75) }
                }
            }
            .padding(38)
        }
        .frame(width: 540, height: 720)
        .clipped()
    }
}

@MainActor
enum LyricPosterRenderer {
    /// Renders the poster at 1080x1440 for sharing/saving. The
    /// cover is awaited first so the shared image carries the
    /// same artwork as the preview, never the placeholder.
    static func image(line: LyricLine, track: Track?) async -> Image? {
        let coverURL = track?.album.picUrl?.resizedImageURL(1024)
        var coverImage: PlatformImage?
        if let coverURL {
            coverImage = await ImageCache.shared.image(for: coverURL)
        }
        let view = LyricPosterView(
            line: line.text,
            translation: line.translation,
            title: track?.name ?? "",
            artist: track?.artistNames ?? "",
            coverURL: coverURL,
            coverImage: coverImage)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        #if os(iOS)
        guard let uiImage = renderer.uiImage else { return nil }
        return Image(uiImage: uiImage)
        #else
        guard let nsImage = renderer.nsImage else { return nil }
        return Image(nsImage: nsImage)
        #endif
    }
}

/// Poster preview + share. The share image is rendered once the
/// cover has loaded (see LyricPosterRenderer), so what is shared
/// matches what is previewed.
struct LyricPosterSheet: View {
    let line: LyricLine
    let track: Track?

    @State private var shareImage: Image?

    var body: some View {
        VStack(spacing: 16) {
            LyricPosterView(
                line: line.text, translation: line.translation,
                title: track?.name ?? "",
                artist: track?.artistNames ?? "",
                coverURL: track?.album.picUrl?.resizedImageURL(1024))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(radius: 18, y: 8)
            if let shareImage {
                ShareLink(item: shareImage,
                          preview: SharePreview("歌词海报", image: shareImage)) {
                    Label("分享 / 保存海报", systemImage: "square.and.arrow.up")
                        .font(.headline)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .liquidGlass(.interactive, tint: Theme.accent.opacity(0.65),
                                     in: Capsule())
                        .foregroundStyle(.white)
                }
            } else {
                ProgressView()
                    .padding(.vertical, 12)
            }
        }
        .padding(24)
        .presentationDetents([.large])
        .task(id: line.id) {
            shareImage = await LyricPosterRenderer.image(line: line, track: track)
        }
    }
}
