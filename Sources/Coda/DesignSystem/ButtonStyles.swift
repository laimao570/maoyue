import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Light press haptic shared by the unified button styles.
/// Fires on touch-down (the press registering), never on release,
/// so it confirms the tap instead of reporting the result.
enum PressHaptics {
    static func light() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.55)
        #endif
    }
}

/// Cards that scale up on hover, scale down on press, with a soft shadow.
struct InteractiveCardStyle: ButtonStyle {
    var showShadow = true
    var hoverScale: CGFloat = 1.02
    var pressScale: CGFloat = 0.98

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .scaleEffect(configuration.isPressed ? pressScale : (isHovering ? hoverScale : 1.0))
            .shadow(
                color: showShadow && isHovering ? .black.opacity(0.15) : .clear,
                radius: isHovering ? 12 : 0,
                x: 0,
                y: isHovering ? 4 : 0
            )
            .animation(AppAnimation.spring, value: configuration.isPressed)
            .animation(AppAnimation.spring, value: isHovering)
            .scrollAwareHover { isHovering = $0 }
        #else
        // iOS used to get opacity only, with no animation: cards
        // felt dead next to every other control (1.4.4 feedback).
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(configuration.isPressed ? AppAnimation.pressDown
                                               : AppAnimation.pressRelease,
                       value: configuration.isPressed)
        #endif
    }
}

/// List rows with a hover background highlight.
struct InteractiveRowStyle: ButtonStyle {
    var cornerRadius: CGFloat = Theme.Radius.standard
    var hoverColor: Color = .primary.opacity(0.06)

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovering || configuration.isPressed ? hoverColor : .clear)
            )
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(AppAnimation.quick, value: configuration.isPressed)
            .animation(AppAnimation.quick, value: isHovering)
            .scrollAwareHover { isHovering = $0 }
        #else
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? hoverColor : .clear)
            )
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(AppAnimation.quick, value: configuration.isPressed)
        #endif
    }
}

/// The unified press style for icon/text buttons app-wide
/// (1.4.4 feedback: "没有交互"). One recipe everywhere: scale
/// 0.97 on touch-down inside 120 ms, release in 160 ms, a light
/// haptic as the press lands, and a distinct disabled look
/// (dimmed, no scale, no haptic). Callers keep their own layout
/// and hit area (>= 44 pt at the call site); only the response
/// is shared. Loading buttons swap their label for a spinner at
/// the call site (see the play/pause buttons) so size never jumps.
struct PressableButtonStyle: ButtonStyle {
    var pressScale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && isEnabled && !reduceMotion
                         ? pressScale : 1.0)
            .opacity(!isEnabled ? 0.45
                     : configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil
                       : configuration.isPressed ? AppAnimation.pressDown
                                                 : AppAnimation.pressRelease,
                       value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed, isEnabled { PressHaptics.light() }
            }
    }
}

/// Filter chips (category pickers).
struct ChipButtonStyle: ButtonStyle {
    var isSelected: Bool

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .font(Theme.Typography.secondary.weight(isSelected ? .semibold : .medium))
            .padding(.horizontal, Theme.Spacing.control)
            .padding(.vertical, Theme.Spacing.small)
            .liquidGlass(isSelected ? .interactive : .clear,
                         tint: isSelected ? Theme.accent.opacity(0.75)
                             : (isHovering ? Color.primary.opacity(0.08) : nil),
                         in: Capsule())
            .foregroundStyle(isSelected ? .white : .primary)
            .scaleEffect(configuration.isPressed ? 0.97 : (isHovering ? 1.03 : 1.0))
            .animation(AppAnimation.spring, value: configuration.isPressed)
            .animation(AppAnimation.spring, value: isHovering)
            .scrollAwareHover { isHovering = $0 }
        #else
        configuration.label
            .font(Theme.Typography.secondary.weight(isSelected ? .semibold : .medium))
            .padding(.horizontal, Theme.Spacing.control)
            .padding(.vertical, Theme.Spacing.small)
            .liquidGlass(isSelected ? .interactive : .clear,
                         tint: isSelected ? Theme.accent.opacity(0.75) : nil,
                         in: Capsule())
            .foregroundStyle(isSelected ? .white : .primary)
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(AppAnimation.spring, value: configuration.isPressed)
        #endif
    }
}

extension ButtonStyle where Self == InteractiveCardStyle {
    static var interactiveCard: InteractiveCardStyle { InteractiveCardStyle() }
}

extension ButtonStyle where Self == InteractiveRowStyle {
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
    /// Same unified recipe under an explicit name for new call sites.
    static var unifiedPress: PressableButtonStyle { PressableButtonStyle() }
}

extension ButtonStyle where Self == ChipButtonStyle {
    static func chip(isSelected: Bool) -> ChipButtonStyle { ChipButtonStyle(isSelected: isSelected) }
}

/// Native Liquid Glass button style for the main/secondary actions that
/// used `.bordered` / `.borderedProminent` (赖猫软件源 standard,
/// 2026-12-31): `.glassProminent` for the primary action, `.glass` for
/// secondary, on OS 26+; the bordered styles remain the pre-OS 26
/// fallback. Native glass brings its own press deformation and
/// disabled dimming, so these buttons lose nothing — they had no
/// custom press response before.
///
/// Deliberately NOT used for the icon/transport buttons on
/// `PressableButtonStyle`: a Button takes exactly one style, and
/// swapping in `.glass` would drop the 1.4.5 unified interaction
/// (0.97 press scale, light haptic on touch-down, dimmed disabled
/// state) and double the glass (their labels already carry
/// `liquidGlass(.clearInteractive)`). Those keep Pressable + native
/// glassEffect on the label, which is the same native glass surface.
private struct CompatGlassButtonStyle: ViewModifier {
    let prominent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(<6.2)
        fallback(content)
        #else
        if #available(iOS 26.0, macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            fallback(content)
        }
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

extension View {
    /// `.buttonStyle(.glass)` / `.glassProminent` on OS 26+, bordered
    /// fallback below. See `CompatGlassButtonStyle` for the trade-off
    /// with `PressableButtonStyle`.
    func compatGlassButtonStyle(prominent: Bool = false) -> some View {
        modifier(CompatGlassButtonStyle(prominent: prominent))
    }
}


/// Shared symbol changes, with the same meaning on the iPadOS 16 fallback.
struct PlayerSymbolTransition: ViewModifier {
    let symbol: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace, options: .speed(1.6)))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: symbol)
        } else {
            content
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: symbol)
        }
    }
}

/// Only explicit user feedback advances this trigger; mounting a row never bounces.
struct PlayerSymbolBounce: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fallbackScale: CGFloat = 1
    @State private var fallbackTask: Task<Void, Never>?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .symbolEffect(.bounce, options: .speed(1.3), value: trigger)
                .symbolEffectsRemoved(reduceMotion)
        } else {
            content
                .scaleEffect(reduceMotion ? 1 : fallbackScale)
                .onChange(of: trigger) { _ in
                    fallbackTask?.cancel()
                    guard !reduceMotion else { fallbackScale = 1; return }
                    fallbackTask = Task { @MainActor in
                        withAnimation(.easeOut(duration: 0.1)) { fallbackScale = 1.12 }
                        do { try await Task.sleep(for: .milliseconds(100)) }
                        catch { return }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.6)) { fallbackScale = 1 }
                    }
                }
                .onDisappear {
                    fallbackTask?.cancel()
                    fallbackTask = nil
                    fallbackScale = 1
                }
        }
    }
}

/// Feedback lives inside the existing hit area, so controls do not move or resize.
struct PlayerTransportButtonStyle: ButtonStyle {
    var diameter: CGFloat = 44
    var tint: Color = .primary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && isEnabled && !reduceMotion ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.45)
            .background {
                Circle()
                    .fill(Theme.ColdGlass.glow
                        .opacity(configuration.isPressed && isEnabled ? 0.18 : 0))
                    .frame(width: diameter, height: diameter)
                    .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            }
            .animation(reduceMotion ? nil
                       : configuration.isPressed ? AppAnimation.pressDown
                                                 : AppAnimation.pressRelease,
                       value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { pressed in
                if pressed, isEnabled { PressHaptics.light() }
            }
    }
}
