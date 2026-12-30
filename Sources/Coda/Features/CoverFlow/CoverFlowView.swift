// SPDX-License-Identifier: AGPL-3.0-or-later
// Cover Flow：横向滑动的立体封面墙。数据来自真实队列 / 本地曲库 /
// 听歌记录，不造假；点按中间封面播放。

import SwiftUI

struct CoverFlowView: View {
    @ObservedObject private var player = PlayerService.shared
    @ObservedObject private var localStore = LocalSourceStore.shared
    #if os(iOS)
    @Environment(\.nowPlayingTransitionNamespace) private var transitionNamespace
    #else
    // macOS has no shared player namespace; a local one keeps the
    // modifier inert (no matching destination in the window).
    @Namespace private var localNamespace
    private var transitionNamespace: Namespace.ID? { localNamespace }
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var centeredID: Int?

    /// Queue first (what is actually playing), then the local library.
    private var tracks: [Track] {
        let queue = player.activeQueue
        if !queue.isEmpty { return queue }
        return localStore.tracks
    }

    var body: some View {
        Group {
            if tracks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("还没有可展示的封面")
                        .font(.headline)
                    Text("先播放一个歌单，或在「本地与服务器」导入歌曲，再回来滑动封面墙。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if #available(iOS 17, macOS 14, *) {
                flow
            } else {
                // iOS 16: plain cover list (scroll-transition APIs are 17+).
                List(tracks) { track in
                    Button {
                        PlayerService.shared.play(tracks: tracks, source: .none, startAt: track)
                    } label: {
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(256)) {
                                RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08))
                            }
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading) {
                                Text(track.name).lineLimit(1)
                                Text(track.artistNames)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Cover Flow")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if centeredID == nil {
                centeredID = player.currentTrack?.id ?? tracks.first?.id
            }
        }
    }

    @available(iOS 17, macOS 14, *)
    private var flow: some View {
        VStack(spacing: 24) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(tracks) { track in
                        cover(track)
                            .containerRelativeFrame(.horizontal, count: 3, spacing: 0)
                            .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                                content
                                    .rotation3DEffect(
                                        .degrees(phase.value * -42),
                                        axis: (x: 0, y: 1, z: 0),
                                        perspective: 0.55
                                    )
                                    .scaleEffect(1 - abs(phase.value) * 0.16)
                                    .opacity(1 - abs(phase.value) * 0.35)
                            }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $centeredID)
            .frame(height: 320)

            if let track = tracks.first(where: { $0.id == centeredID }) ?? tracks.first {
                VStack(spacing: 4) {
                    Text(track.name)
                        .font(.title3.bold())
                        .lineLimit(1)
                    Text(track.artistNames)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button {
                        PlayerService.shared.play(
                            tracks: tracks, source: .none, startAt: track)
                    } label: {
                        Label("播放这首", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 10)
                            .background(Theme.accent,
                                        in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                }
                .padding(.horizontal, 24)
            }
            Spacer()
        }
        .padding(.top, 24)
    }

    private func cover(_ track: Track) -> some View {
        VStack(spacing: 0) {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(1024)) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.accent.opacity(0.18))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(Theme.accent)
                    }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
            .modifier(CoverFlowMatchedCover(
                trackID: track.id,
                isCentered: centeredID == track.id,
                isPlayerPresented: player.showNowPlaying,
                namespace: transitionNamespace,
                reduceMotion: reduceMotion))
            // Floor reflection, fading out.
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(1024)) {
                Color.clear
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .scaleEffect(y: -1)
            .opacity(0.22)
            .mask(
                LinearGradient(colors: [.black.opacity(0.7), .clear],
                               startPoint: .bottom, endPoint: .top)
            )
            .frame(height: 70)
            .clipped()
        }
        .padding(.horizontal, 6)
        .onTapGesture {
            if centeredID == track.id {
                PlayerService.shared.play(tracks: tracks, source: .none, startAt: track)
            } else {
                withAnimation { centeredID = track.id }
            }
        }
    }
}


/// Phase-4 seamless transition, Cover Flow side: only the centred
/// cover carries the matched-geometry identity the player artwork
/// uses, and it yields (isSource false) while the player is up so
/// the two never fight over the frame. Home cards are playlists,
/// not tracks, so they keep the mini-player flight that already
/// exists; this identity is track-scoped.
private struct CoverFlowMatchedCover: ViewModifier {
    let trackID: Int
    let isCentered: Bool
    let isPlayerPresented: Bool
    let namespace: Namespace.ID?
    let reduceMotion: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isCentered, !reduceMotion, let namespace {
            content.matchedGeometryEffect(
                id: "coverflow-cover-\(trackID)",
                in: namespace,
                isSource: !isPlayerPresented)
        } else {
            content
        }
    }
}
