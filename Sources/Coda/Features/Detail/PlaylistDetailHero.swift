// Adapted from MeloX's PlaylistDetailContent.swift at
// 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI

/// Shared collection header: search above the hero on both iPhone and iPad.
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
    var posterStyle = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if usesWideDetailHeader {
            IPadDetailHeader(artworkURL: artworkURL, title: title,
                                 subtitle: subtitle, avatarURL: avatarURL,
                                 metadataText: metadataText, searchText: $filter,
                                 searchFocused: $searchFocused, searchPlaceholder: searchPlaceholder,
                                 isLoading: isLoading, actions: actions)
        } else {
            VStack(spacing: 0) {
                // Search is static page chrome. Keep its actual geometry rather
                // than presenting it as the first, cover-like skeleton block.
                PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                      placeholder: searchPlaceholder)
                    .disabled(isLoading)
                .padding(.horizontal, phoneLayout.contentInset)
                .padding(.top, Theme.Spacing.small)

                PlaylistDetailHero(artworkURL: artworkURL, title: title,
                                       subtitle: subtitle, avatarURL: avatarURL,
                                       metadataText: metadataText, isLoading: isLoading,
                                       onArtworkTap: onArtworkTap,
                                       artworkMenuContent: artworkMenuContent,
                                       artworkMenuAccessibilityLabel: artworkMenuAccessibilityLabel,
                                       posterStyle: posterStyle,
                                       actions: actions)
            }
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
    @ViewBuilder var actions: () -> Actions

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

    private var phoneHero: some View {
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
        // 海报式：整幅宽度、近方形铺满，底部渐隐进页面背景；
        // 官方专辑海报上的歌手亲笔签名随原图完整保留，不另造签名。
        if posterStyle {
            return AnyView(
                Group {
                    if isLoading {
                        SkeletonView(cornerRadius: 0)
                    } else {
                        CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
                    }
                }
                .frame(width: availableWidth, height: availableWidth * 0.98)
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.35)],
                                   startPoint: .center, endPoint: .bottom)
                        .frame(height: availableWidth * 0.36)
                        .allowsHitTesting(false)
                }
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

            more()
                #if os(macOS)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        // Adjacent glass controls merge their lighting on OS 26+.
        .compatGlassContainer(spacing: Theme.Spacing.control)
        .frame(maxWidth: 328)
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
