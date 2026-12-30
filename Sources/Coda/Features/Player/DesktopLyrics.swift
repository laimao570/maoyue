#if os(macOS)
import AppKit
import SwiftUI

/// LyricsX-style desktop lyrics: a borderless, transparent, screen-sized
/// window that never becomes key. Only the lyric box is hit-testable
/// (transparent regions pass clicks through); position is stored as two
/// 0…1 factors so display changes and multi-monitor setups just work.
@MainActor
final class DesktopLyricsController {
    static let shared = DesktopLyricsController()

    private var window: NSWindow?
    private var observers: [NSObjectProtocol] = []

    private init() {}

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil {
            let window = KeylessWindow(
                contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true
            )
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            window.sharingType = .none // keep lyrics out of screenshots/recordings
            window.isReleasedWhenClosed = false

            let host = NSHostingView(rootView: DesktopLyricsSurface())
            host.layer?.backgroundColor = .clear
            window.contentView = host
            self.window = window

            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.updateFrame() }
            })
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.updateFrame() }
            })
        }
        updateFrame()
        window?.orderFrontRegardless()
    }

    func hide() {
        window?.orderOut(nil)
    }

    func sync(with enabled: Bool) {
        enabled ? show() : hide()
    }

    private func updateFrame() {
        guard let window else { return }
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        window.setFrame(screen.visibleFrame, display: true)
    }
}

/// A borderless window that never steals focus.
private final class KeylessWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Content

/// Screen-sized transparent surface positioning the lyric box by two 0…1
/// factors (x from left, y from top), draggable with an 8pt center snap.
private struct DesktopLyricsSurface: View {
    @StateObject private var player = PlayerService.shared
    @StateObject private var settings = SettingsManager.shared

    @AppStorage("desktopLyrics.xFactor") private var xFactor = 0.5
    @AppStorage("desktopLyrics.yFactor") private var yFactor = 0.9
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let centered = settings.desktopLyricsCentered
            let effectiveX = centered ? 0.5 : xFactor
            let base = CGPoint(x: geo.size.width * effectiveX, y: geo.size.height * yFactor)
            DesktopLyricsBox()
                .position(x: base.x + (centered ? 0 : dragOffset.width),
                          y: base.y + dragOffset.height)
                .gesture(
                    // Global coordinate space: measuring the drag in the box's
                    // own (moving) space feedback-loops and flings it off screen.
                    DragGesture(coordinateSpace: .global)
                        .onChanged { value in
                            // When centred, only vertical movement matters.
                            dragOffset = centered
                                ? CGSize(width: 0, height: value.translation.height)
                                : value.translation
                        }
                        .onEnded { value in
                            if !centered {
                                var x = (base.x + value.translation.width) / geo.size.width
                                if abs(x - 0.5) * geo.size.width < 8 { x = 0.5 }
                                xFactor = min(max(x, 0.02), 0.98)
                            }
                            var y = (base.y + value.translation.height) / geo.size.height
                            if abs(y - 0.5) * geo.size.height < 8 { y = 0.5 }
                            yFactor = min(max(y, 0.02), 0.98)
                            dragOffset = .zero
                        }
                )
        }
        .environmentObject(player)
        .environmentObject(settings)
    }
}

private struct DesktopLyricsBox: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager
    @State private var isHovering = false

    private var currentLine: LyricLine? {
        guard player.isPlaying || PlayerService.shared.progress > 0,
              let lyrics = player.lyrics, !lyrics.isEmpty,
              let index = lyricsCursor.activeIndex else { return nil }
        return lyrics.lines[index]
    }

    var body: some View {
        Group {
            if let line = currentLine, !line.text.isEmpty {
                // The box itself stays put; only the text crossfades and the
                // capsule width eases to the new line's size.
                VStack(spacing: 5) {
                    if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                        Text(romaji)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.78))
                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                            .contentTransition(.opacity)
                    }
                    LyricText(
                        line: line,
                        size: 26,
                        weight: .bold,
                        color: .white,
                        alignment: .center,
                        rounded: true
                    )
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .contentTransition(.opacity)
                    if settings.showLyricsTranslation, let translation = line.translation {
                        Text(translation)
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.78))
                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                            .contentTransition(.opacity)
                    }
                }
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 26)
                .padding(.vertical, 10)
                // Clear Liquid Glass floating over the desktop, dark-tinted
                // so white lyrics stay legible on bright wallpaper. The
                // legacy clear tier is a static translucent wash, so older
                // macOS keeps the same see-through bar (no opaque slab).
                .liquidGlass(.clear, tint: .black.opacity(0.35),
                             in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
                .overlay(alignment: .bottom) {
                    if isHovering { hoverControls.offset(y: 44) }
                }
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.18)) { isHovering = hovering }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: currentLine?.id)
        .animation(.easeInOut(duration: 0.25), value: currentLine == nil)
        .fixedSize()
    }

    /// Transport controls revealed on hover, in one glass capsule below
    /// the lyric bar. Clicks land on the buttons; dragging elsewhere on
    /// the bar still moves it (the drag gesture lives on the surface).
    private var hoverControls: some View {
        HStack(spacing: 4) {
            controlButton("backward.fill", label: "上一首") { player.previous() }
            controlButton(player.isPlaying ? "pause.fill" : "play.fill",
                          label: player.isPlaying ? "暂停" : "播放") { player.togglePlayPause() }
            controlButton("forward.fill", label: "下一首") { player.next() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .liquidGlass(.interactive, tint: .black.opacity(0.35), in: Capsule())
        // Keep controls up while the pointer travels down to them.
        .onHover { hovering in if hovering { isHovering = true } }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func controlButton(_ symbol: String, label: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

#else
import SwiftUI

@MainActor
final class DesktopLyricsController {
    static let shared = DesktopLyricsController()
    private init() {}
    var isVisible: Bool { false }
    func show() {}
    func hide() {}
    func sync(with enabled: Bool) {}
}
#endif
