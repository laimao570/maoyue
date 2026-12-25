import SwiftUI

/// Presentation state for the account section. Sheets, alerts and dialogs are
/// hosted on the settings Form (see `MusicAccountsPresenter`): on iOS a
/// presentation attached to a Section/row is torn down when the List re-renders.
@MainActor
final class MusicAccountsPresentation: ObservableObject {
    @Published var addingProvider: MusicProvider?
    @Published var errorMessage: String?
    @Published var pendingRemoval: MusicAccount?
}

struct MusicAccountsSection: View {
    @ObservedObject private var manager = MusicAccountManager.shared
    @ObservedObject var presentation: MusicAccountsPresentation
    // A tap that lands while a switch is in flight is remembered, not
    // dropped: when the switch finishes, the latest pending target is
    // switched to. The manager still runs one switch at a time.
    @State private var pendingAccount: MusicAccount?
    @State private var pendingGuest: MusicProvider?
    /// Stack order, front card first. Empty means "current account first,
    /// then saved order, then guest cards"; tapping an exposed edge moves
    /// that card to the front (and switches to it).
    @State private var stackOrder: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var stackExtra: CGFloat { CGFloat(min(max(0, stackedItems.count - 1), 5)) }
    private var stackWidth: CGFloat { 132 + stackExtra * 30 }
    private var stackHeight: CGFloat { 214 + stackExtra * 7 }

    @ViewBuilder
    private var accountStack: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(stackedItems.enumerated()), id: \.element.id) { depth, item in
                stackedCard(item, depth: depth)
            }
        }
    }

    @ViewBuilder
    private func stackedCard(_ item: StackItem, depth: Int) -> some View {
        let d: CGFloat = CGFloat(min(depth, 5))
        let isTop: Bool = depth == 0
        let opacity: Double = isTop ? 1 : max(0.62, 1 - Double(d) * 0.09)
        let saturation: Double = isTop ? 1 : max(0.55, 1 - Double(d) * 0.11)
        let shadowColor: Color = item.brandColor.opacity(isTop ? 0.38 : 0.18)
        let shadowRadius: CGFloat = isTop ? 16 : 8
        let shadowX: CGFloat = isTop ? 0 : 3
        let shadowY: CGFloat = isTop ? 8 : 4
        stackCard(item, isTop: isTop)
            .offset(x: d * 30, y: d * 7)
            .scaleEffect(1 - d * 0.022, anchor: .topLeading)
            .rotation3DEffect(.degrees(Double(d) * -5), axis: (x: 0, y: 1, z: 0), anchor: .leading, perspective: 0.55)
            .opacity(opacity)
            .saturation(saturation)
            .shadow(color: shadowColor, radius: shadowRadius, x: shadowX, y: shadowY)
            .zIndex(Double(stackedItems.count - depth))
    }

    var body: some View {
        Section("账号管理") {
            // Stacked cards (洋洋定版): the current account sits on top,
            // the rest peek out from behind on the right edge. Tapping an
            // exposed edge springs that card to the front and switches to
            // it; login/remove buttons only act on the front card so an
            // edge tap can never hit them by accident.
            // Parallel stack (洋洋定版，不要扇形): cards stay parallel,
            // each deeper card shifts right and slightly down so its edge
            // peeks out, with perspective tilt, dimming and brand colour
            // kept so every exposed edge reads clearly. No fan rotation.
            accountStack
            .frame(width: stackWidth, height: stackHeight, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 12)
            .animation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.72), value: stackOrder)
            .listRowInsets(EdgeInsets())
            .accessibilityIdentifier("musicAccountCards")
            if stackedItems.count > 1 {
                Text("点后面露出的卡片边缘，浮到最上面并切换账号")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
            }
            Menu {
                ForEach(MusicProvider.allCases) { provider in
                    Button(provider.name) {
                        // Scanning adds the account to the list; the active platform stays as is.
                        presentation.addingProvider = provider
                    }
                }
            } label: {
                actionLabel("添加账号", systemImage: "person.badge.plus")
            }
            .modifier(AccountActionStyle(isMenu: true))
            .disabled(manager.isSwitching)
            Button {
                do {
                    Platform.copyToPasteboard(string: try manager.exportLoginData())
                    ToastCenter.shared.show("登录数据已复制到剪贴板")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("导出登录数据到剪贴板", systemImage: "square.and.arrow.up")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            Button {
                do {
                    let count = try manager.importLoginData(Platform.pasteboardString ?? "")
                    ToastCenter.shared.show(count > 0 ? "已导入 \(count) 个账号，可在列表中切换" : "当前账号已登录，无需重复导入")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("从剪贴板导入登录数据", systemImage: "square.and.arrow.down")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            // The row stays in the layout and only its height animates:
            // inserting/removing the row made every section below jump up
            // and down on each switch, and the text could spill over the
            // rows below while the layout settled.
            Group {
                if manager.isSwitching {
                    ProgressView("正在切换账号…")
                        .padding(.leading, 16)
                        .padding(.vertical, 6)
                }
            }
            .frame(height: manager.isSwitching ? nil : 0, alignment: .top)
            .clipped()
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets())
            .animation(AppAnimation.standard, value: manager.isSwitching)
        }
        .task(id: "\(manager.currentID ?? "guest")|\(manager.accounts.map { "\($0.id):\($0.credentials.hashValue)" }.sorted().joined(separator: "|"))") {
            do { try manager.rememberCurrent() } catch { presentation.errorMessage = error.localizedDescription }
            await manager.refreshMemberships()
        }
        .onChange(of: manager.isSwitching) { switching in
            guard !switching else { return }
            if let item = pendingAccount {
                pendingAccount = nil
                if item.id != manager.currentID {
                    Task { await perform { try await manager.select(item) } }
                }
            } else if let provider = pendingGuest {
                pendingGuest = nil
                if !manager.isBrowsingAsGuest(provider) {
                    Task { await perform { try await manager.browseAsGuest(provider) } }
                }
            }
        }
    }
    private func accountCard(_ item: MusicAccount, isTop: Bool) -> some View {
        let isCurrent = manager.currentID == item.id
        return VStack(spacing: 8) {
            CachedAsyncImage(url: item.avatarURL.flatMap(URL.init(string:))) {
                ZStack {
                    Circle().fill(.quaternary.opacity(0.5))
                    Text(String(item.nickname.prefix(1)))
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 72, height: 72)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(isCurrent ? Theme.accent : .clear, lineWidth: 2))
            .overlay(alignment: .bottomTrailing) {
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, Theme.accent)
                }
            }
            .padding(.top, 4)
            Text(item.nickname).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(item.provider.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(membershipTitle(item))
                .font(.caption)
                .foregroundStyle(item.membership?.membership.isMember == true ? Theme.accent : .secondary)
                .lineLimit(1)
        }
        .padding(.bottom, 4)
        .padding(12)
        .frame(width: 132)
        .background { AccountCardBackground(color: item.provider.brandColor, isCurrent: isCurrent) }
        .overlay(alignment: .topLeading) {
            AccountValidityBadge(status: manager.validity(for: item)).padding(12)
        }
        .overlay(alignment: .topTrailing) {
            Button(role: .destructive) { presentation.pendingRemoval = item } label: {
                Image(systemName: "minus.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .padding(8)
            .disabled(manager.isSwitching || !isTop)
            .opacity(isTop ? 1 : 0)
            .accessibilityLabel("移除\(item.nickname)")
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            bringToFront("account:\(item.id)")
            guard !isCurrent else { return }
            requestSwitch(to: item)
        }
        .contextMenu {
            if !isCurrent { Button("切换到此账号", systemImage: "arrow.left.arrow.right") { requestSwitch(to: item) } }
            Button("移除账号", systemImage: "minus.circle", role: .destructive) { presentation.pendingRemoval = item }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityHint(isCurrent ? "使用中" : "轻点切换到此账号")
    }
    /// The active account always leads; the rest keep their saved order
    /// (`sorted` is stable). Guest cards are untouched and stay after these.
    private var orderedAccounts: [MusicAccount] {
        guard let current = manager.currentID else { return manager.accounts }
        return manager.accounts.sorted { lhs, rhs in
            (lhs.id == current) && (rhs.id != current)
        }
    }

    private enum StackItem: Identifiable {
        case account(MusicAccount)
        case guest(MusicProvider)
        var id: String {
            switch self {
            case .account(let item): return "account:\(item.id)"
            case .guest(let provider): return "guest:\(provider.id)"
            }
        }
        var brandColor: Color {
            switch self {
            case .account(let item): return item.provider.brandColor
            case .guest(let provider): return provider.brandColor
            }
        }
    }

    /// Front-first stack: explicit tap order wins, new/removed cards fall
    /// back to current-first saved order so the stack never loses a card.
    private var stackedItems: [StackItem] {
        let base: [StackItem] = orderedAccounts.map(StackItem.account) + guestProviders.map(StackItem.guest)
        guard !stackOrder.isEmpty else { return base }
        let byID = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
        let front = stackOrder.compactMap { byID[$0] }
        let rest = base.filter { !stackOrder.contains($0.id) }
        return front + rest
    }

    @ViewBuilder
    private func stackCard(_ item: StackItem, isTop: Bool) -> some View {
        switch item {
        case .account(let account): accountCard(account, isTop: isTop)
        case .guest(let provider): guestCard(provider, isTop: isTop)
        }
    }

    private func bringToFront(_ id: String) {
        var order = stackedItems.map(\.id)
        guard order.first != id, let index = order.firstIndex(of: id) else { return }
        order.remove(at: index)
        order.insert(id, at: 0)
        if reduceMotion { stackOrder = order }
        else { withAnimation(.spring(response: 0.48, dampingFraction: 0.72)) { stackOrder = order } }
    }

    /// Platforms without a saved account, plus the one currently browsed signed out.
    private var guestProviders: [MusicProvider] {
        let saved = Set(manager.accounts.map(\.provider))
        return MusicProvider.allCases.filter { !saved.contains($0) || manager.isBrowsingAsGuest($0) }
    }

    /// A blank card for a platform with no account: tapping browses it as a guest,
    /// and its login button adds an account for that platform.
    private func guestCard(_ provider: MusicProvider, isTop: Bool) -> some View {
        let isCurrent = manager.isBrowsingAsGuest(provider)
        return VStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                Image(systemName: "person.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 72, height: 72)
            .overlay(Circle().strokeBorder(isCurrent ? Theme.accent : .clear, lineWidth: 2))
            .overlay(alignment: .bottomTrailing) {
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, Theme.accent)
                }
            }
            .padding(.top, 4)
            Text(isCurrent ? "游客" : "未登录").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
            Text(provider.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button("登录") { presentation.addingProvider = provider }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.borderless)
                .disabled(manager.isSwitching || !isTop)
                .opacity(isTop ? 1 : 0)
                .lineLimit(1)
        }
        .padding(.bottom, 4)
        .padding(12)
        .frame(width: 132)
        .background { AccountCardBackground(color: provider.brandColor, isCurrent: isCurrent, dashed: !isCurrent) }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            bringToFront("guest:\(provider.id)")
            guard !isCurrent else { return }
            requestGuest(provider)
        }
        .contextMenu {
            if !isCurrent {
                Button("以游客身份浏览", systemImage: "arrow.left.arrow.right") {
                    requestGuest(provider)
                }
            }
            Button("登录\(provider.name)", systemImage: "person.badge.plus") { presentation.addingProvider = provider }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityLabel("\(provider.name)，未登录")
        .accessibilityHint(isCurrent ? "正在以游客身份浏览" : "轻点以游客身份浏览")
    }

    /// The label spans the row so the whole row, not just its text, is tappable.
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func perform(_ action: () async throws -> Void) async {
        do { try await action() } catch { presentation.errorMessage = error.localizedDescription }
    }
    /// A tap during a switch is queued (latest wins) instead of dropped:
    /// when the switch finishes, the onChange above fires the pending
    /// target. The manager still runs one switch at a time, and tapping
    /// the already-selected card stays a no-op.
    private func requestSwitch(to item: MusicAccount) {
        guard item.id != manager.currentID else { return }
        if manager.isSwitching { pendingAccount = item; pendingGuest = nil; return }
        Task { await perform { try await manager.select(item) } }
    }
    private func requestGuest(_ provider: MusicProvider) {
        guard !manager.isBrowsingAsGuest(provider) else { return }
        if manager.isSwitching { pendingGuest = provider; pendingAccount = nil; return }
        Task { await perform { try await manager.browseAsGuest(provider) } }
    }
    private func membershipTitle(_ item: MusicAccount) -> String { manager.membershipTitle(for: item) }
}


/// Platform brand colours for the parallel stack: each card carries its
/// platform tint so the exposed edges read as a colour strip.
extension MusicProvider {
    var brandColor: Color {
        switch self {
        case .netease: return Color(red: 0.90, green: 0.05, blue: 0.16)
        case .qq: return Color(red: 0.16, green: 0.76, blue: 0.47)
        case .kugou: return Color(red: 0.14, green: 0.62, blue: 0.98)
        case .qishui: return Color(red: 0.10, green: 0.78, blue: 0.82)
        case .bodian: return Color(red: 0.55, green: 0.36, blue: 0.96)
        }
    }
}

/// Card face: brand-tinted gradient over a material base, a soft gloss
/// sweeping from the top-leading corner, and a hairline rim that catches
/// light on the exposed edge. Current card gets a stronger tint and rim.
struct AccountCardBackground: View {
    let color: Color
    let isCurrent: Bool
    var dashed = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(LinearGradient(
                colors: [color.opacity(isCurrent ? 0.34 : 0.20), color.opacity(isCurrent ? 0.12 : 0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.fill(LinearGradient(
                colors: [.white.opacity(0.38), .white.opacity(0.06), .clear],
                startPoint: .topLeading, endPoint: .center))
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.75), color.opacity(isCurrent ? 0.65 : 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                style: StrokeStyle(lineWidth: isCurrent ? 1.4 : 1, dash: dashed ? [5, 4] : []))
        }
    }
}

/// Whether the saved login still works on its platform: green valid, red expired,
/// gray while checking or when the platform cannot tell.
struct AccountValidityBadge: View {
    let status: MusicAccountValidity

    var body: some View {
        StatusDot(color: color, isChecking: status == .checking, help: status.rawValue,
                  accessibilityLabel: "登录状态：\(status.rawValue)")
    }

    private var color: Color {
        switch status {
        case .valid: return .green
        case .invalid: return .red
        case .checking, .unknown: return .gray
        }
    }
}

/// An 8 pt status dot that breathes while a check runs.
struct StatusDot: View {
    let color: Color
    var isChecking = false
    let help: String
    let accessibilityLabel: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The timeline is paused unless the dot is breathing.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPulsing)) { context in
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .opacity(opacity(at: context.date))
        }
        .frame(width: 8, height: 8)
        .animation(.easeInOut(duration: 0.25), value: color)
        .animation(.easeInOut(duration: 0.25), value: isChecking)
        .help(help)
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
    }

    private var isPulsing: Bool { isChecking && !reduceMotion }

    private func opacity(at date: Date) -> Double {
        guard isChecking else { return 1 }
        guard isPulsing else { return 0.5 }
        let phase = (sin(date.timeIntervalSinceReferenceDate * .pi / 0.75) + 1) / 2
        return 0.25 + 0.55 * phase
    }
}

/// macOS Forms draw Buttons bordered and Menus as native pop-up buttons with
/// their own icon metrics; render all account actions through one button style
/// and one label layout so icons share a column and titles line up.
struct AccountActionStyle: ViewModifier {
    var isMenu = false

    func body(content: Content) -> some View {
        #if os(macOS)
        Group {
            if isMenu {
                content.menuStyle(.button).menuIndicator(.hidden)
            } else {
                content
            }
        }
        // Plain lets a Menu render its SwiftUI label instead of a native pop-up button.
        .buttonStyle(.plain)
        .labelStyle(AccountActionLabelStyle())
        .foregroundStyle(Theme.accent)
        .tint(Theme.accent)
        #else
        content
        #endif
    }
}

#if os(macOS)
private struct AccountActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .frame(width: 20, alignment: .center)
            configuration.title
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}
#endif

/// Apply to the settings Form, not to a Section, so presentations survive List updates.
struct MusicAccountsPresenter: ViewModifier {
    @ObservedObject var presentation: MusicAccountsPresentation
    @ObservedObject private var manager = MusicAccountManager.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: $presentation.addingProvider) { LoginSheet(addingProvider: $0) }
            .alert("账号操作失败", isPresented: Binding(get: { presentation.errorMessage != nil }, set: { if !$0 { presentation.errorMessage = nil } })) {
                Button("好", role: .cancel) { presentation.errorMessage = nil }
            } message: { Text(presentation.errorMessage ?? "") }
            .confirmationDialog("移除此账号？", isPresented: Binding(get: { presentation.pendingRemoval != nil }, set: { if !$0 { presentation.pendingRemoval = nil } }), titleVisibility: .visible) {
                if let item = presentation.pendingRemoval {
                    Button("移除账号", role: .destructive) {
                        Task {
                            do { try await manager.remove(item) } catch { presentation.errorMessage = error.localizedDescription }
                            presentation.pendingRemoval = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { presentation.pendingRemoval = nil }
            } message: { Text("移除本机保存的登录凭证，之后可以重新登录。") }
    }
}

struct LoginSheet: View {
    /// Set when adding an account from account management: scan for this platform without switching to it.
    var addingProvider: MusicProvider? = nil
    @EnvironmentObject private var account: AccountStore
    var body: some View {
        let provider = addingProvider ?? account.provider
        if provider == .netease { NeteaseLoginSheet(addsAccount: addingProvider != nil) }
        else { PlatformLoginSheet(provider: provider, addsAccount: addingProvider != nil) }
    }
}
