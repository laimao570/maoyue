// SPDX-License-Identifier: AGPL-3.0-or-later
// Meowlody 轻量品牌彩蛋与横屏歌词桌面钟组件（可直接嵌入任意页面）。

import SwiftUI

/// 极简耳尖轻动猫耳加载 / 空状态视图。
/// 仅在空歌单、断网或初次同步时使用，平时不打扰界面；尊重系统减弱动态效果。
struct MeowEarLoaderView: View {
    var accent: Color = Theme.accent
    var size: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var twitchLeft = false
    @State private var twitchRight = false

    var body: some View {
        ZStack {
            // Left ear
            MeowEarShape()
                .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: size * 0.048, lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.34, height: size * 0.34)
                .rotationEffect(.degrees(twitchLeft ? -9 : 0), anchor: .bottomTrailing)
                .offset(x: -size * 0.24, y: -size * 0.24)

            // Right ear
            MeowEarShape()
                .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: size * 0.048, lineCap: .round, lineJoin: .round))
                .scaleEffect(x: -1, y: 1)
                .frame(width: size * 0.34, height: size * 0.34)
                .rotationEffect(.degrees(twitchRight ? 8 : 0), anchor: .bottomLeading)
                .offset(x: size * 0.24, y: -size * 0.24)

            // Soft contour
            MeowHeadShape()
                .stroke(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: size * 0.048, lineCap: .round))
                .frame(width: size * 0.72, height: size * 0.48)
                .offset(y: size * 0.06)

            // Eyes
            HStack(spacing: size * 0.22) {
                Circle().fill(Color.primary.opacity(0.85)).frame(width: size * 0.085, height: size * 0.085)
                Circle().fill(Color.primary.opacity(0.85)).frame(width: size * 0.085, height: size * 0.085)
            }
            .offset(y: size * 0.02)

            // Smile
            Path { path in
                let w = size * 0.14
                path.move(to: CGPoint(x: 0, y: 0))
                path.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w / 2, y: w * 0.65))
            }
            .stroke(accent, style: StrokeStyle(lineWidth: size * 0.042, lineCap: .round))
            .frame(width: size * 0.14, height: size * 0.08)
            .offset(y: size * 0.16)
        }
        .frame(width: size, height: size * 0.88)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.35).repeatForever(autoreverses: true).delay(0.8)) {
                twitchLeft = true
            }
            withAnimation(.easeInOut(duration: 0.38).repeatForever(autoreverses: true).delay(1.3)) {
                twitchRight = true
            }
        }
    }
}

private struct MeowEarShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY * 0.72))
        return p
    }
}

private struct MeowHeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addCurve(
            to: CGPoint(x: rect.midX, y: rect.maxY),
            control1: CGPoint(x: rect.minX - rect.width * 0.06, y: rect.maxY * 0.8),
            control2: CGPoint(x: rect.midX - rect.width * 0.28, y: rect.maxY)
        )
        p.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control1: CGPoint(x: rect.midX + rect.width * 0.28, y: rect.maxY),
            control2: CGPoint(x: rect.maxX + rect.width * 0.06, y: rect.maxY * 0.8)
        )
        return p
    }
}

/// 极简喵爪微光动效修饰器：收藏/双击点赞时轻闪一下并上浮消散。
struct MeowPawBurstModifier: ViewModifier {
    let trigger: Int
    var color: Color = Theme.accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animating = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if animating && !reduceMotion {
                    MeowPawIcon()
                        .fill(color)
                        .frame(width: 22, height: 22)
                        .offset(y: animating ? -18 : 0)
                        .scaleEffect(animating ? 1.2 : 0.5)
                        .opacity(animating ? 0 : 0.92)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: trigger) { _ in
                guard !reduceMotion else { return }
                animating = false
                withAnimation(.easeOut(duration: 0.52)) {
                    animating = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                    animating = false
                }
            }
    }
}

private struct MeowPawIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width
        let h = rect.height
        // Main pad
        p.addEllipse(in: CGRect(x: w * 0.28, y: h * 0.44, width: w * 0.44, height: h * 0.40))
        // Three toes
        p.addEllipse(in: CGRect(x: w * 0.14, y: h * 0.20, width: w * 0.22, height: h * 0.22))
        p.addEllipse(in: CGRect(x: w * 0.39, y: h * 0.08, width: w * 0.22, height: h * 0.22))
        p.addEllipse(in: CGRect(x: w * 0.64, y: h * 0.20, width: w * 0.22, height: h * 0.22))
        return p
    }
}

extension View {
    /// 点赞 / 收藏触发的克制喵爪微光动效。
    func meowPawBurst(trigger: Int, color: Color = Theme.accent) -> some View {
        modifier(MeowPawBurstModifier(trigger: trigger, color: color))
    }
}

/// 横屏极简“歌词桌面钟”视图（StandBy 风格）。
/// 使用当前歌曲封面主色做呼吸光影，搭配大号时钟、当前歌词和细鎏金进度条。
struct StandByLyricsClockView: View {
    let songTitle: String
    let artistName: String
    let lyricLine: String
    let progress: Double
    var accent: Color = Theme.accent
    var onDismiss: (() -> Void)?

    var body: some View {
        ZStack {
            RadialGradient(
                colors: [accent.opacity(0.36), Color(red: 0.04, green: 0.05, blue: 0.08)],
                center: UnitPoint(x: 0.22, y: 0.45),
                startRadius: 20,
                endRadius: 520
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(context.date, style: .time)
                            .font(.system(size: 56, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    if let onDismiss {
                        Button("返回", action: onDismiss)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                }

                Spacer()

                Text(lyricLine.isEmpty ? songTitle : lyricLine)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)

                Spacer()

                VStack(alignment: .leading, spacing: 8) {
                    Text("\(songTitle) · \(artistName)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.18))
                            Capsule()
                                .fill(LinearGradient(
                                    colors: [Color(red: 0.99, green: 0.90, blue: 0.54),
                                             Color(red: 0.96, green: 0.62, blue: 0.04),
                                             Color(red: 1.0, green: 0.98, blue: 0.92)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ))
                                .frame(width: max(0, geo.size.width * min(1, max(0, progress))))
                                .shadow(color: Color(red: 0.98, green: 0.75, blue: 0.14).opacity(0.65), radius: 6)
                        }
                    }
                    .frame(height: 3)
                }
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
        }
    }
}
