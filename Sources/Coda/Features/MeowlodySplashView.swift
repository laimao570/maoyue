import SwiftUI

/// 开屏动画开关（设置「外观、歌词与交互 → 开屏动画」，默认开）
enum MeowlodySplash {
    static let key = "meowlody.splash.on"
}

/// 开屏动画：猫系列统一一套（与 Meowdeo / Meowdrama 同风格/大小/时长/节奏）——
/// 深蓝底 #1B2F5D + App 图标原图（MaoyueLogo，168）入场汇聚后只抖一下，
/// 「Meowlody / 喵的旋律」随后浮现，整体上移淡出露出已在加载的首页。
/// 纯 overlay 盖在已启动的首页上，不挡数据加载；点按任意处立即跳过；
/// 只在冷启动出现一次，回前台不重播。设置里可关闭。
struct MeowlodySplashView: View {
    let dismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var shakeX: CGFloat = 0
    @State private var exiting = false
    @State private var finished = false

    /// 猫系列深蓝，与 AppIcon 底色同色，图标方形图边缘无缝融入。
    private let brandBlue = Color(red: 27 / 255, green: 47 / 255, blue: 93 / 255) // #1B2F5D
    private let lightBlue = Color(red: 169 / 255, green: 214 / 255, blue: 255 / 255) // #A9D6FF

    var body: some View {
        ZStack {
            brandBlue.ignoresSafeArea()
            VStack(alignment: .center, spacing: 30) {
                logo
                VStack(alignment: .center, spacing: 12) {
                    Text("Meowlody")
                        .font(.system(size: 36, weight: .heavy))
                        .tracking(2)
                        .offset(x: 1)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                    Capsule()
                        .fill(LinearGradient(colors: [lightBlue, .white, lightBlue],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: appeared ? 72 : 8, height: 3)
                    Text("喵的旋律")
                        .font(.system(size: 17, weight: .medium))
                        .tracking(3)
                        .offset(x: 1.5)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.82))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .ignoresSafeArea()
            .offset(x: shakeX, y: exiting ? -24 : 0)
            .scaleEffect(exiting ? 1.04 : 1)
            .opacity(exiting ? 0 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .statusBarHidden(true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Meowlody，喵的旋律")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("点按跳过开屏")
        .accessibilityIdentifier("meowlody.splash")
        .task { await play() }
    }

    private var logo: some View {
        Image("MaoyueLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 168, height: 168)
            .scaleEffect(appeared ? 1 : 0.82)
            .opacity(appeared ? 1 : 0)
            .accessibilityHidden(true)
    }

    private func play() async {
        withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) {
            appeared = true
        }
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 650 : 540))
        guard !finished else { return }
        if !reduceMotion {
            for x: CGFloat in [-7, 6, -4, 2, 0] {
                withAnimation(.linear(duration: 0.045)) { shakeX = x }
                try? await Task.sleep(for: .milliseconds(45))
                guard !finished else { return }
            }
        }
        try? await Task.sleep(for: .milliseconds(reduceMotion ? 250 : 620))
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        withAnimation(.easeIn(duration: 0.32)) { exiting = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(340))
            dismiss()
        }
    }
}
