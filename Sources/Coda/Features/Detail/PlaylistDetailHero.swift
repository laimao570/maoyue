// Adapted from MeloX's PlaylistDetailContent.swift at
// 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Shared collection header. On the phone every playlist/album/library
/// collection uses the full-bleed poster header (2026-12-31, 洋洋哥哥:
/// 所有歌单都换成大海报铺满，按 A-Lin 专辑页的高度大小来做）: the cover
/// fills the top ~45% of the screen under the navigation bar, fades into
/// the page background at its lower edge, and title / avatar / metadata
/// sit over that fade. The search field no longer takes a row of its
/// own — it lives in the poster's "…" glass menu and expands under the
/// header when chosen, so in-playlist search is kept, just not on show.
/// iPad/Mac keep the wide header (with its search field) unchanged.
struct PlaylistHeader<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    @Binding var filter: String
    @Binding var searchFocused: Bool
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    /// Tap handler for the cover artwork on iPhone; nil means not tappable.
    /// The iPad header does not wire this.
    var onArtworkTap: (() -> Void)? = nil
    /// Optional menu content for the artwork; forwarded to the hero (phone
    /// only). When provided, tapping the artwork opens the menu instead of
    /// calling onArtworkTap.
    var artworkMenuContent: (() -> AnyView)? = nil
    /// Accessibility label for the artwork menu button.
    var artworkMenuAccessibilityLabel: String? = nil
    /// 专辑页大封面海报：封面铺满上半屏（官方海报含歌手签名，不裁切）。
    /// 2026-12-31 起所有歌单详情默认海报式，不再只有专辑。
    var posterStyle = true
    /// Representative track whose official dynamic cover may play on the
    /// poster. Callers pass it only when the poster artwork IS that
    /// track's album cover (album page, cover fell back to the first
    /// track, daily/library/total/cross lists built from the first
    /// track) — a custom playlist cover must never be replaced by some
    /// song's motion artwork. Nil keeps the static poster.
    var dynamicTrack: Track? = nil
    /// The "…" menu content, floated as a glass circle on the poster
    /// (top trailing, level with the system back button). The header
    /// prepends the in-playlist search item. Callers hide the duplicate
    /// "…" in the action row (PlaylistPrimaryActions.showsMoreButton).
    var posterMoreMenu: (() -> AnyView)? = nil
    @ViewBuilder var actions: () -> Actions

    @State private var showSearch = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var searchExpanded: Bool {
        showSearch || !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if usesWideDetailHeader {
            IPadDetailHeader(artworkURL: artworkURL, title: title,
                                 subtitle: subtitle, avatarURL: avatarURL,
                                 metadataText: metadataText, searchText: $filter,
                                 searchFocused: $searchFocused, searchPlaceholder: searchPlaceholder,
                                 isLoading: isLoading, actions: actions)
        } else {
            VStack(spacing: 0) {
                PlaylistDetailHero(artworkURL: artworkURL, title: title,
                                       subtitle: subtitle, avatarURL: avatarURL,
                                       metadataText: metadataText, isLoading: isLoading,
                                       onArtworkTap: onArtworkTap,
                                       artworkMenuContent: artworkMenuContent,
                                       artworkMenuAccessibilityLabel: artworkMenuAccessibilityLabel,
                                       posterStyle: posterStyle,
                                       dynamicTrack: dynamicTrack,
                                       posterMoreMenu: posterStyle ? { AnyView(posterMenuItems) } : nil,
                                       actions: actions)
                if posterStyle && searchExpanded && !isLoading {
                    HStack(spacing: Theme.Spacing.tight) {
                        PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                              placeholder: searchPlaceholder)
                        Button("取消") {
                            filter = ""
                            searchFocused = false
                            withAnimation(reduceMotion ? nil : AppAnimation.standard) {
                                showSearch = false
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, phoneLayout.contentInset)
                    .padding(.bottom, Theme.Spacing.small)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    /// Search first, then the page's own menu items — one "…" on the
    /// poster carries both, exactly where the reference puts it.
    @ViewBuilder
    private var posterMenuItems: some View {
        Button {
            withAnimation(reduceMotion ? nil : AppAnimation.standard) {
                showSearch = true
            }
            searchFocused = true
        } label: {
            Label(searchPlaceholder, systemImage: "magnifyingglass")
        }
        if let posterMoreMenu {
            posterMoreMenu()
        }
    }
}

/// The same search surface above phone heroes and iPad detail headers.
struct PlaylistSearchBar: View {
    @ScaledMetric(relativeTo: .body) private var controlHeight = Theme.Layout.controlHeight
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String = String(localized: "在歌单中搜索")

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
            PlaylistInlineSearchField(text: $text, isFocused: $isFocused,
                                      placeholder: placeholder)
        }
        .padding(.horizontal, Theme.Spacing.component)
        // A UIKit text field can accept extra vertical space from the
        // scroll header. Give the capsule a concrete control height.
        .frame(height: controlHeight)
        .compatGlass(interactive: true, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playlistSearchBar")
    }
}

/// One tappable piece of the hero metadata line ("19 关注 · 5 粉丝 · 6 歌单").
/// A nil action renders plain text.
struct HeroMetadataSegment: Identifiable {
    let id = UUID()
    let text: String
    let action: (() -> Void)?
    let accessibilityLabel: String?

    init(text: String, action: (() -> Void)? = nil, accessibilityLabel: String? = nil) {
        self.text = text
        self.action = action
        self.accessibilityLabel = accessibilityLabel
    }
}

/// Collection header with the author avatar and actions.
struct PlaylistDetailHero<Actions: View>: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var isLoading = false
    /// Fixed artwork edge for the profile hero (the default 68%-of-width cover is
    /// far too large for an avatar). Nil keeps the old cover sizing.
    var artworkSize: CGFloat? = nil
    /// Tap handlers for the profile hero: avatar opens the avatar editor,
    /// title opens the nickname editor. Nil means not tappable.
    var onArtworkTap: (() -> Void)? = nil
    var onTitleTap: (() -> Void)? = nil
    /// Optional menu content for the artwork; when provided, tapping the artwork
    /// opens the menu instead of calling onArtworkTap, so the photo-source
    /// chooser anchors to the image like the quality menu anchors to its pill.
    var artworkMenuContent: (() -> AnyView)? = nil
    /// Accessibility label for the artwork menu button.
    var artworkMenuAccessibilityLabel: String? = nil
    /// Tappable metadata pieces; nil keeps the old single-line metadata text.
    var metadataSegments: [HeroMetadataSegment]? = nil
    var posterStyle = false
    var dynamicTrack: Track? = nil
    var posterMoreMenu: (() -> AnyView)? = nil
    @ViewBuilder var actions: () -> Actions

    @ObservedObject private var settings = SettingsManager.shared
    @State private var availableWidth: CGFloat = 320
    @ScaledMetric(relativeTo: .title2) private var titleLineHeight: CGFloat = 26
    @ScaledMetric(relativeTo: .title3) private var subtitleLineHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var metadataLineHeight: CGFloat = 18

    var body: some View {
        if usesWideDetailHeader {
            IPadDetailHeader(artworkURL: artworkURL, title: title,
                                 subtitle: subtitle, avatarURL: avatarURL,
                                 metadataText: metadataText, circularArtwork: circularArtwork,
                                 showsAvatar: showsAvatar, isLoading: isLoading, actions: actions)
        } else {
            phoneHero
        }
    }

    @ViewBuilder
    private var phoneHero: some View {
        if posterStyle {
            posterHero
        } else {
            classicPhoneHero
        }
    }

    private var classicPhoneHero: some View {
        VStack(spacing: 0) {
            artworkButton
                .shadow(color: .black.opacity(posterStyle ? 0 : 0.18), radius: 18, y: 10)

            Group {
                if isLoading {
                    SkeletonView(cornerRadius: 4)
                        .frame(width: min(availableWidth - 48, 220), height: titleLineHeight)
                } else {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(Theme.Typography.detailTitle)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onTitleTap?()
                    }
                }
            }
            .padding(.top, Theme.Spacing.page)
            .padding(.horizontal, phoneLayout.contentInset)

            HStack(spacing: Theme.Spacing.small) {
                if showsAvatar {
                    Group {
                        if isLoading {
                            SkeletonView(cornerRadius: 12)
                        } else {
                            CachedAsyncImage(url: avatarURL?.resizedImageURL(80), animated: false) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: posterStyle ? 40 : 24, height: posterStyle ? 40 : 24)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
                }
                if isLoading {
                    SkeletonView(cornerRadius: 4).frame(width: 112, height: subtitleLineHeight)
                } else {
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.top, Theme.Spacing.small)
            .padding(.horizontal, phoneLayout.contentInset)

            Group {
                if isLoading {
                    SkeletonView(cornerRadius: 4).frame(width: 180, height: metadataLineHeight)
                } else if let metadataSegments {
                    HStack(spacing: 0) {
                        ForEach(Array(metadataSegments.enumerated()), id: \.element.id) { index, segment in
                            if index > 0 {
                                Text(" · ")
                                    .font(Theme.Typography.secondary.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            if let action = segment.action {
                                Button(action: action) {
                                    Text(segment.text)
                                        .font(Theme.Typography.secondary.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(segment.accessibilityLabel ?? segment.text)
                            } else {
                                Text(segment.text)
                                    .font(Theme.Typography.secondary.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                } else {
                    Text(metadataText)
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.top, Theme.Spacing.small)
            .padding(.horizontal, phoneLayout.contentInset)

            actions()
                .padding(.top, Theme.Spacing.component)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.section)
        .padding(.bottom, Theme.Spacing.section)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }


    /// Full-bleed poster header measured off the A-Lin reference
    /// （寂寞不痛专辑页）: artwork from the very top of the screen to
    /// ~45% of screen height, lower edge fading into the page
    /// background, title / avatar / 首数·时长 centred over the fade,
    /// "…" glass circle floating top-trailing level with the system
    /// back glass circle. The official poster artwork is shown whole
    /// at the highest tier each CDN serves, so a singer signature
    /// printed on the official cover （图2 的 A-Lin 手写体、图1 的薛之谦
    /// 签名） rides along untouched — no signature is ever fabricated
    /// or overlaid from elsewhere.
    private var posterHeight: CGFloat {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            return UIScreen.main.bounds.height * 0.45
        }
        #endif
        return availableWidth * 1.18
    }

    /// Status bar + navigation bar height the poster must slide under.
    /// Read from the key window (the scroll content's own safe area is
    /// not reliable once the poster offsets itself).
    private var topChromeHeight: CGFloat {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return 0 }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        return (window?.safeAreaInsets.top ?? 47) + 44
        #else
        return 0
        #endif
    }

    private var posterHero: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                artworkButton
                    .frame(width: availableWidth, height: posterHeight)
                    .clipped()
                    // Bottom fade into whatever the page background is
                    // (DetailArtworkBackground's artwork-tinted palette):
                    // mask alpha, not a painted colour, so the fade
                    // always lands on the real background.
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.58),
                            .init(color: .black.opacity(0.55), location: 0.82),
                            .init(color: .clear, location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    }
                posterTitleBlock
                    .padding(.horizontal, phoneLayout.contentInset)
                    .padding(.bottom, Theme.Spacing.component)
                if let posterMoreMenu, !isLoading {
                    VStack {
                        HStack {
                            Spacer()
                            Menu { posterMoreMenu() } label: { PlaylistMoreLabel() }
                                .accessibilityLabel("更多操作")
                                .accessibilityIdentifier("posterMoreActions")
                        }
                        Spacer()
                    }
                    .padding(.horizontal, phoneLayout.contentInset)
                    // Level with the system back glass circle, which
                    // floats over the poster on the leading side.
                    .padding(.top, max(8, topChromeHeight - Theme.Layout.detailActionHeight + 6))
                }
            }
            .frame(width: availableWidth, height: posterHeight)
            // Slide the poster under the status/navigation bars so it
            // truly铺满 from the top edge; layout height shrinks by the
            // same amount, so the action row follows the fade.
            .padding(.top, -topChromeHeight)

            actions()
                .padding(.top, Theme.Spacing.component)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, Theme.Spacing.section)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
    }

    private var posterTitleBlock: some View {
        VStack(spacing: Theme.Spacing.small) {
            if isLoading {
                SkeletonView(cornerRadius: 4)
                    .frame(width: min(availableWidth - 48, 220), height: titleLineHeight)
                SkeletonView(cornerRadius: 20).frame(width: 40, height: 40)
                SkeletonView(cornerRadius: 4).frame(width: 180, height: metadataLineHeight)
            } else {
                Text(title)
                    .font(Theme.Typography.detailTitle)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                    .contentShape(Rectangle())
                    .onTapGesture { onTitleTap?() }
                HStack(spacing: Theme.Spacing.small) {
                    if showsAvatar {
                        CachedAsyncImage(url: avatarURL?.resizedImageURL(320), animated: false) {
                            // Apple Music gives no avatar: pink note
                            // mark, never the grey person (2026-12-31).
                            if subtitle.contains("Apple Music") {
                                AccountAvatarPlaceholder(provider: .apple,
                                                         nickname: subtitle, size: 40)
                            } else {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 40, height: 40)
                        .clipShape(Circle())
                        .accessibilityHidden(true)
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Theme.Typography.secondary.weight(.medium))
                            .lineLimit(1)
                    }
                }
                if !metadataText.isEmpty {
                    Text(metadataText)
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .frame(maxWidth: .infinity)
        // The fade zone can be bright artwork; a soft shadow keeps the
        // title/avatar/meta legible without a painted scrim band.
        .shadow(color: .black.opacity(0.28), radius: 10, y: 2)
    }

    /// The artwork as a menu button when menu content is provided, otherwise
    /// the plain image with its tap handler.
    ///
    /// The image itself is never the Menu's label: iOS presents a Menu via
    /// UIContextMenuInteraction, which hides the label and shows a snapshot
    /// preview instead — and the image's snapshot comes out blank white, so
    /// the artwork vanished for as long as the menu was open (and the
    /// circular clip returned one frame late on close, flashing square).
    /// Instead the image stays a plain sibling view and the Menu is
    /// overlaid on it with a transparent label of the same size, so the
    /// system hides/snapshots only the transparent layer: same tap area,
    /// same menu anchor, image always visible.
    @ViewBuilder
    private var artworkButton: some View {
        if let artworkMenuContent {
            artwork
                .overlay {
                    Menu { artworkMenuContent() } label: {
                        Color.clear
                    }
                    .accessibilityLabel(artworkMenuAccessibilityLabel ?? String(localized: "更多操作"))
                }
        } else {
            // Keep the tap target reachable for VoiceOver when it does
            // something (the cover opens the centered chooser); artwork
            // with no tap stays hidden, as before.
            artwork
                .accessibilityHidden(onArtworkTap == nil)
                .accessibilityLabel(artworkMenuAccessibilityLabel ?? String(localized: "更多操作"))
                .accessibilityAddTraits(.isButton)
                .onTapGesture { onArtworkTap?() }
        }
    }

    private var artwork: some View {
        // 海报式：整幅宽度铺满、底部渐隐进页面背景（mask 在 posterHero）；
        // 官方海报上的歌手亲笔签名随最高画质原图完整保留，不另造签名。
        // 详情大图分级：这里要各平台最高档（Apple 3000 / 网易云原图 /
        // QQ·酷狗·酷我各自最高 tier，见 resizedImageURL)，列表小图仍走
        // 各自的小尺寸请求，高清图进 ImageCache 缓存复用。
        if posterStyle {
            return AnyView(
                ZStack {
                    if isLoading {
                        SkeletonView(cornerRadius: 0)
                    } else {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(3000), animated: false)
                    }
                    // Official dynamic cover over the static poster when
                    // this collection's artwork has one (Apple → 网易云 →
                    // QQ, low-quality-square gate kept inside the model);
                    // no motion artwork, no layer — the static poster
                    // simply stays. Lyric cover is never used here.
                    #if os(iOS)
                    if let dynamicTrack, !isLoading {
                        DynamicCoverArtworkView(track: dynamicTrack, cover: nil,
                                                isPlaying: true,
                                                motionEnabled: settings.motionCoverEnabled,
                                                lyricEnabled: false,
                                                gated: false)
                    }
                    #endif
                }
                .frame(width: availableWidth, height: posterHeight)
                .clipped()
            )
        }
        let size = artworkSize ?? min(availableWidth * 0.68, 300)
        return AnyView(Group {
            if isLoading {
                // Size the skeleton itself, independently of an empty image's proposal.
                SkeletonView(cornerRadius: circularArtwork ? size / 2 : 12)
            } else {
                CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
            }
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: circularArtwork ? size / 2 : 12,
                                        style: .continuous))
        )
    }
}

/// One tablet layout for every collection/profile hero. Page callers supply
/// content and actions; search placement and bottom alignment live here.
private struct IPadDetailHeader<Actions: View>: View {
    let artworkURL: String?
    let title: String
    let subtitle: String
    let avatarURL: String?
    let metadataText: String
    var circularArtwork = false
    var showsAvatar = true
    var searchText: Binding<String>? = nil
    var searchFocused: Binding<Bool>? = nil
    var searchPlaceholder: String = String(localized: "在歌单中搜索")
    var isLoading = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        MusicLibraryHeaderLayout(title: title, icon: nil, coverURL: artworkURL,
                                 circularCover: circularArtwork, isLoading: isLoading, usesPlaylistActions: true,
                                 searchText: searchText, searchFocused: searchFocused,
                                 searchPlaceholder: searchPlaceholder) {
            EmptyView()
        } metadata: {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    if showsAvatar, let avatarURL {
                        CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                    }
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .lineLimit(2)
                }
                Text(metadataText)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            actions()
        }
    }
}

private enum PlaylistActionMetrics {
    static let height = Theme.Layout.detailActionHeight
}

/// Three-button action row with playlist subscription.
struct PlaylistPrimaryActions<More: View>: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    let isSaved: Bool
    let canSave: Bool
    let canPlay: Bool
    let isSaving: Bool
    let onToggleSaved: () -> Void
    let onPlayAll: () -> Void
    var leadingIcon: String? = nil
    var primaryTitle: LocalizedStringKey = "播放"
    var primaryIcon: String? = "play.fill"
    var showsSaveButton = true
    /// False when the "…" already floats on the poster header, so the
    /// action row is just save + play (reference layout).
    var showsMoreButton = true
    var saveAccessibilityLabel: String? = nil
    var saveAccessibilityIdentifier = "playlistSubscribe"
    var horizontalPadding: CGFloat? = nil
    @ViewBuilder var more: () -> More

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if showsSaveButton {
                Button(action: onToggleSaved) {
                    Group {
                        if let leadingIcon {
                            Image(systemName: leadingIcon)
                        } else {
                            CollectionStarIcon(isSelected: isSaved)
                        }
                    }
                        .font(.title2.weight(.semibold))
                        .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
                        .compatGlass(interactive: true, in: Circle())
                        // The legacy glass background does not participate in hit testing.
                        // Make the entire visible control tappable, including empty icon space.
                        .contentShape(Circle())
                }
                .disabled(!canSave || isSaving)
                .accessibilityLabel(saveAccessibilityLabel
                    ?? (isSaved ? String(localized: "取消收藏歌单") : String(localized: "收藏歌单")))
                .accessibilityIdentifier(saveAccessibilityIdentifier)
            }

            Button(action: onPlayAll) {
                Group {
                    if let primaryIcon {
                        Label(primaryTitle, systemImage: primaryIcon)
                    } else {
                        Text(primaryTitle)
                    }
                }
                    .font(Theme.Typography.cardTitle)
                    .frame(minWidth: 116, maxWidth: .infinity)
                    .frame(height: PlaylistActionMetrics.height)
                    .foregroundStyle(colorScheme == .dark ? .black : .white)
                    .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
            }
            .disabled(!canPlay)

            if showsMoreButton {
                more()
                #if os(macOS)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        // Adjacent glass controls merge their lighting on OS 26+.
        .compatGlassContainer(spacing: Theme.Spacing.control)
        // Phone poster layout: the play row spans the content width
        // like the reference; wide headers keep the compact row.
        .frame(maxWidth: usesWideDetailHeader ? 328 : .infinity)
        .padding(.horizontal, horizontalPadding ?? (usesWideDetailHeader ? 0 : phoneLayout.contentInset))
    }
}

struct PlaylistMoreLabel: View {
    var icon = "ellipsis"

    var body: some View {
        Image(systemName: icon)
            .font(.title2.weight(.semibold))
            .frame(width: PlaylistActionMetrics.height, height: PlaylistActionMetrics.height)
            #if os(macOS)
            // Let Menu own mouse tracking across the whole visible control.
            // An interactive glass label can capture clicks before NSMenu does.
            .compatGlass(in: Circle())
            .contentShape(Rectangle())
            #else
            .compatGlass(interactive: true, in: Circle())
            #endif
    }
}

struct MusicLibraryActionSkeleton: View {
    var phoneLayout = PhonePageLayout()
    private var usesWideDetailHeader: Bool { !phoneLayout.isEnabled }
    var showsSaveButton = true

    var body: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.control) {
            if showsSaveButton { SkeletonView(cornerRadius: 28).frame(width: 56, height: 56) }
            SkeletonView(cornerRadius: 28).frame(minWidth: 116, maxWidth: .infinity).frame(height: 56)
            SkeletonView(cornerRadius: 28).frame(width: 56, height: 56)
        }
        .frame(maxWidth: 328)
        .padding(.horizontal, usesWideDetailHeader ? 0 : phoneLayout.contentInset)
    }
}
