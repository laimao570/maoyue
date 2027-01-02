import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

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
    var forceExpandToken = 0
    // A tap that lands while a switch is in flight is remembered, not
    // dropped: when the switch finishes, the latest pending target is
    // switched to. The manager still runs one switch at a time.
    @State private var pendingAccount: MusicAccount?
    @State private var pendingGuest: MusicProvider?
    /// Stack order, front card first. Empty means "current account first,
    /// then saved order, then guest cards". Swiping / indicator taps only
    /// browse (bring a card to the front) and never switch accounts, so
    /// looking through the cards cannot stop the song: switching happens
    /// only on an explicit tap of the front card (or its context menu),
    /// because an account switch resets the player (queue, stream and
    /// reporting belong to the old account).
    @State private var stackOrder: [String] = []
    @State private var editingAppleProfile = false
    @State private var appleNicknameDraft = ""
    #if os(iOS)
    @State private var appleAvatarItem: PhotosPickerItem?
    #endif
    @State private var dragOffset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Aligned stack (洋洋定版，不要错开): every card shares the exact
    // same frame, no offset/scale/tilt. Only the front card shows;
    // swipe or tap the indicator pills to browse another card
    // (front only, no account switch, song keeps playing), tap the
    // front card itself to switch. The card fills the whole cell row width
    // (洋洋定版); indicators sit below
    // with wide 16pt spacing.
    private var stackHeight: CGFloat { 216 }

    @ViewBuilder
    private var accountStack: some View {
        // Only the front card is in the hierarchy. Keeping every card
        // stacked at opacity 0 let a hidden card's context menu win
        // the long press (洋洋 2026-12-30: long-pressing one
        // platform's card offered another platform's login), and the
        // edge-to-edge frame
        // clipped the card shadow so cards looked shifted. One card,
        // inset like the rows below, identity pinned to the item.
        Group {
            if let item = stackedItems.first {
                stackedCard(item, depth: 0)
                    .id(item.id)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: stackHeight)
        .offset(x: dragOffset)
        .simultaneousGesture(swipeGesture)
    }


    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                dragOffset = max(-64, min(64, value.translation.width * 0.55))
            }
            .onEnded { value in
                let width: CGFloat = value.translation.width
                dragOffset = 0
                guard abs(width) > 56, abs(width) > abs(value.translation.height) else { return }
                cycle(width < 0 ? 1 : -1)
            }
    }

    /// Indicator pills under the card, spaced wide (16pt) so each is an
    /// easy tap target; the front card's pill stretches and fills.
    @ViewBuilder
    private var stackIndicators: some View {
        HStack(spacing: 16) {
            ForEach(Array(baseItems.enumerated()), id: \.element.id) { depth, item in
                let isTop: Bool = stackedItems.first?.id == item.id
                Capsule()
                    .fill(item.brandColor.opacity(isTop ? 1 : 0.30))
                    .frame(width: isTop ? 28 : 12, height: 6)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .onTapGesture { browse(item) }
                    .accessibilityLabel("查看第\(depth + 1)张账号卡")
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.72), value: stackOrder)
    }

    @ViewBuilder
    private func stackedCard(_ item: StackItem, depth: Int) -> some View {
        let isTop: Bool = depth == 0
        stackCard(item, isTop: isTop)
            .opacity(isTop ? 1 : 0)
            .allowsHitTesting(isTop)
            .shadow(color: Color.black.opacity(isTop ? 0.16 : 0),
                    radius: 18, x: 0, y: 9)
            .zIndex(Double(stackedItems.count - depth))
    }

    private func cycle(_ step: Int) {
        // Rotate the whole ring instead of moving one card to the front.
        // Moving only the next card front puts the old front card second,
        // so the next same-direction swipe picks it again and two cards
        // ping-pong forever (the other three are never reached). Rotating
        // keeps the fixed circular order: repeated swipes walk through
        // every card in sequence and wrap around.
        var order = stackedItems.map(\.id)
        guard order.count > 1 else { return }
        if step > 0 {
            order.append(order.removeFirst())
        } else {
            order.insert(order.removeLast(), at: 0)
        }
        setStackOrder(order)
    }

    /// Browse only: bring the card to the front without switching the
    /// account. Fix for "左右滑动账号卡片歌就停了": swipe used to call
    /// `requestSwitch`/`requestGuest`, and every account switch runs
    /// `resetForMusicAccountChange()`, which pauses, clears the engine
    /// and empties the queue. Browsing must not touch the player at
    /// all; only tapping the front card switches.
    private func browse(_ item: StackItem) {
        bringToFront(item.id)
    }

    var body: some View {
        // Keep this a bare Section: sheet/task/onChange live on the
        // account-card row inside, not on the section wrapper. With
        // modifiers wrapping the section the Form dropped its header
        // on the phone tab, so 「账号管理」 vanished above 快捷插件
        // (洋洋 2027-01-02, 1.5.6 screenshot: only six titles).
        SettingsCollapsibleSection("账号管理", forceExpandToken: forceExpandToken) {
            // Aligned stack (洋洋定版，不要错开、不要扇形): all cards
            // share one frame, front card only. Swipe / indicator pills
            // browse without switching (song keeps playing); tap the
            // front card to switch account.
            // Login/remove only act on the front card.
            VStack(spacing: 18) {
                accountStack
                if stackedItems.count > 1 { stackIndicators }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 16)
            .animation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.72), value: stackOrder)
            .listRowInsets(EdgeInsets())
            .accessibilityIdentifier("musicAccountCards")
            .sheet(isPresented: $editingAppleProfile) {
                NavigationStack {
                    Form {
                        Section {
                            TextField("昵称（例如：赖猫）", text: $appleNicknameDraft)
                            #if os(iOS)
                            PhotosPicker(selection: $appleAvatarItem, matching: .images) {
                                Label("选择头像照片", systemImage: "photo.on.rectangle")
                            }
                            #endif
                        } footer: {
                            Text("苹果不向第三方开放 Apple 账户头像和昵称，这里选的只存在本机，账号卡、转盘和歌单头像都会用它。")
                        }
                    }
                    .navigationTitle("Apple Music 头像昵称")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { editingAppleProfile = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                Task {
                                    var jpeg: Data?
                                    #if os(iOS)
                                    if let item = appleAvatarItem,
                                       let data = try? await item.loadTransferable(type: Data.self),
                                       let image = UIImage(data: data) {
                                        jpeg = image.jpegData(compressionQuality: 0.85)
                                    }
                                    #endif
                                    do {
                                        try AppleMusicAPI.shared.saveCustomProfile(
                                            nickname: appleNicknameDraft, avatarJPEG: jpeg)
                                        try manager.rememberCurrent()
                                        await AccountStore.shared.refreshLibrary()
                                    } catch {
                                        presentation.errorMessage = error.localizedDescription
                                    }
                                    editingAppleProfile = false
                                }
                            }
                        }
                    }
                }
            }
            .task(id: "\(manager.currentID ?? "guest")|\(manager.accounts.map { "\($0.id):\($0.credentials.hashValue)" }.sorted().joined(separator: "|"))") {
                // 先让设置页首帧与点按落定再刷八个账号（1.5.2
                // 真机设置点不开）：挂载即全量网络刷新+逐个落盘
                // 发布，会把 Form 重渲染堵在点按前面。
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                do { try manager.rememberCurrent() } catch { presentation.errorMessage = error.localizedDescription }
                await manager.refreshMemberships()
            }
            .onChange(of: manager.isSwitching) { switching in
                guard !switching else { return }
                if let item = pendingAccount {
                    pendingAccount = nil
                    if item.id != manager.currentID {
                        Task { await perform { try await manager.select(item, preservePlayback: true) } }
                    }
                } else if let provider = pendingGuest {
                    pendingGuest = nil
                    if !manager.isBrowsingAsGuest(provider) {
                        Task { await perform { try await manager.browseAsGuest(provider, preservePlayback: true) } }
                    }
                }
            }
            if stackedItems.count > 1 {
                Text("左右滑动查看账号，不会停歌；点卡片才切换账号")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
            }
            Menu {
                ForEach(MusicProvider.allCases.filter(\.supportsLogin)) { provider in
                    Button(provider.name) {
                        // Scanning adds the account to the list; the active platform stays as is.
                        presentation.addingProvider = provider
                    }
                }
            } label: {
                actionLabel("添加账号", systemImage: "person.fill.badge.plus")
            }
            .modifier(AccountActionStyle(isMenu: true))
            .disabled(manager.isSwitching)
            Button {
                do {
                    Platform.copyToPasteboard(string: try manager.exportLoginData())
                    ToastCenter.shared.show("登录数据已复制到剪贴板")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("导出登录数据到剪贴板", systemImage: "square.and.arrow.up.fill")
            }
            .modifier(AccountActionStyle())
            .disabled(manager.isSwitching)
            Button {
                do {
                    let count = try manager.importLoginData(Platform.pasteboardString ?? "")
                    ToastCenter.shared.show(count > 0 ? "已导入 \(count) 个账号，可在列表中切换" : "当前账号已登录，无需重复导入")
                } catch { presentation.errorMessage = error.localizedDescription }
            } label: {
                actionLabel("从剪贴板导入登录数据", systemImage: "square.and.arrow.down.fill")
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
    }
    private func accountCard(_ item: MusicAccount, isTop: Bool) -> some View {
        let isCurrent = manager.currentID == item.id
        let brand = item.provider.brandColor
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                AccountValidityBadge(status: manager.validity(for: item))
                Text(item.provider.name)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isCurrent {
                    Text("使用中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                } else if isTop {
                    Text("点卡片切换")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(brand)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(brand.opacity(0.12), in: Capsule())
                }
            }
            Spacer(minLength: 10)
            // 58pt avatar: bound the decode to 192px instead of the
            // platform's full-size original (same tier the orbit uses
            // at 256 for its 92pt hero, scaled down for this surface).
            CachedAsyncImage(url: item.avatarURL?.resizedImageURL(192)) {
                AccountAvatarPlaceholder(provider: item.provider,
                                         nickname: item.nickname, size: 58)
            }
            .frame(width: 58, height: 58)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(
                LinearGradient(colors: [brand.opacity(0.85), brand.opacity(0.25)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: isCurrent ? 2 : 1.2))
            .overlay(alignment: .bottomTrailing) {
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white, Theme.accent)
                        .background(Circle().fill(Color.clear).liquidGlass(.clear, in: Circle()).padding(1))
                        .offset(x: 2, y: 2)
                }
            }
            Text(item.nickname)
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 12)
            MembershipBadge(title: membershipTitle(item), provider: item.provider,
                            isMember: item.membership?.membership.isMember == true)
                .padding(.top, 7)
            if let notice = manager.accountNotice(for: item) {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(manager.validity(for: item) == .invalid
                                     ? Color.red : Color.orange)
                    .lineLimit(1)
                    .padding(.top, 5)
            }
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, minHeight: 216, alignment: .topLeading)
        .background {
            ZStack {
                AccountCardBackground(color: brand, isCurrent: isCurrent)
                AccountCardArt(provider: item.provider, seed: item.id + item.nickname,
                               detail: accountArtDetail(item))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Button(role: .destructive) { presentation.pendingRemoval = item } label: {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.red)
                    .background(Circle().fill(Color.clear).liquidGlass(.clear, in: Circle()).padding(1))
            }
            .buttonStyle(.borderless)
            .padding(.bottom, 14)
            .padding(.trailing, 16)
            .disabled(manager.isSwitching || !isTop)
            .opacity(isTop ? 1 : 0)
            .accessibilityLabel("删除账号\(item.nickname)")
        }
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {
            bringToFront("account:\(item.id)")
            guard !isCurrent else { return }
            requestSwitch(to: item)
        }
        .contextMenu {
            if item.provider == .apple {
                Button("设置头像和昵称", systemImage: "person.crop.circle.badge.plus") {
                    appleNicknameDraft = AppleMusicAPI.shared.nickname == "Apple Music 资料库"
                        ? "" : AppleMusicAPI.shared.nickname
                    editingAppleProfile = true
                }
            }
            if !isCurrent { Button("切换到此账号", systemImage: "arrow.left.arrow.right") { requestSwitch(to: item) } }
            Button("删除账号", systemImage: "trash", role: .destructive) { presentation.pendingRemoval = item }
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
    /// Fixed card order (current account first, then saved order, then
    /// guest cards). Swiping rotates this ring; it never reorders it.
    private var baseItems: [StackItem] {
        orderedAccounts.map(StackItem.account) + guestProviders.map(StackItem.guest)
    }

    private var stackedItems: [StackItem] {
        let base = baseItems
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

    /// Rotate the ring so `id` is front, preserving the circular order
    /// of every other card (indicator taps / card taps). Extracting the
    /// card and inserting it at the front would break the sequence and
    /// make later swipes ping-pong between two cards.
    private func bringToFront(_ id: String) {
        let order = stackedItems.map(\.id)
        guard order.first != id, let index = order.firstIndex(of: id) else { return }
        setStackOrder(Array(order[index...]) + Array(order[..<index]))
    }

    private func setStackOrder(_ order: [String]) {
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
        let brand = provider.brandColor
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(brand).frame(width: 7, height: 7)
                Text(provider.name)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isCurrent {
                    Text("使用中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                } else if isTop {
                    Text("点卡片切换")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(brand)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(brand.opacity(0.12), in: Capsule())
                }
            }
            Spacer(minLength: 10)
            ZStack {
                Circle().fill(brand.opacity(0.08))
                Circle().strokeBorder(brand.opacity(0.45),
                                      style: StrokeStyle(lineWidth: 1.4, dash: [5, 4]))
                Image(systemName: "person.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(brand.opacity(0.75))
            }
            .frame(width: 58, height: 58)
            .overlay(alignment: .bottomTrailing) {
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white, Theme.accent)
                        .background(Circle().fill(Color.clear).liquidGlass(.clear, in: Circle()).padding(1))
                        .offset(x: 2, y: 2)
                }
            }
            Text(isCurrent ? "游客" : "未登录")
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.top, 12)
            if provider.supportsLogin {
            Button("登录") { presentation.addingProvider = provider }
                .font(.caption.weight(.semibold))
                .foregroundStyle(brand)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(brand.opacity(0.12), in: Capsule())
                .buttonStyle(.borderless)
                .disabled(manager.isSwitching || !isTop)
                .opacity(isTop ? 1 : 0)
                .lineLimit(1)
                .padding(.top, 7)
            } else {
                Text("游客可用 · 搜索播放")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(brand)
                    .padding(.top, 7)
            }
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, minHeight: 216, alignment: .topLeading)
        .background {
            ZStack {
                AccountCardBackground(color: brand, isCurrent: isCurrent, dashed: !isCurrent)
                AccountCardArt(provider: provider, seed: provider.id,
                               detail: isCurrent ? "游客模式" : "未登录")
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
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
            if provider.supportsLogin {
                Button("登录\(provider.name)", systemImage: "person.badge.plus") { presentation.addingProvider = provider }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [.isButton])
        .accessibilityLabel("\(provider.name)，未登录")
        .accessibilityHint(isCurrent ? "正在以游客身份浏览" : "轻点以游客身份浏览")
    }

    /// The label spans the row so the whole row, not just its text, is tappable.
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        // 与主题模式等行标题同一类：前面一律Meowlody 蓝图标块，标题同列对齐，
        // 不再是光秃秃的蓝色符号。
        HStack(spacing: SettingsLayout.iconSpacing) {
            SettingsRowIcon(icon: systemImage)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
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
        Task { await perform { try await manager.select(item, preservePlayback: true) } }
    }
    private func requestGuest(_ provider: MusicProvider) {
        guard !manager.isBrowsingAsGuest(provider) else { return }
        if manager.isSwitching { pendingGuest = provider; pendingAccount = nil; return }
        Task { await perform { try await manager.browseAsGuest(provider, preservePlayback: true) } }
    }
    private func membershipTitle(_ item: MusicAccount) -> String { manager.membershipTitle(for: item) }

    /// Real facts for the card's right side: login validity and when the
    /// membership was last verified. Nothing invented — unknown states
    /// say so.
    private func accountArtDetail(_ item: MusicAccount) -> String {
        var lines = ["登录状态 · \(manager.validity(for: item).rawValue)"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        if let verifiedAt = manager.lastVerifiedAt(for: item) {
            lines.append("最近验证 · \(formatter.string(from: verifiedAt))")
        }
        if let checkedAt = item.membership?.checkedAt {
            formatter.dateFormat = "M月d日"
            let label = item.provider == .apple ? "订阅核验" : "会员核验"
            lines.append("\(label) · \(formatter.string(from: checkedAt))")
        }
        return lines.joined(separator: "\n")
    }
}


/// Platform brand colours: each card and its indicator pill carry
/// the platform tint.
extension MusicProvider {
    var brandColor: Color {
        switch self {
        case .netease: return Color(red: 0.90, green: 0.05, blue: 0.16)
        case .qq: return Color(red: 0.16, green: 0.76, blue: 0.47)
        case .kugou: return Color(red: 0.14, green: 0.62, blue: 0.98)
        case .qishui: return Color(red: 0.10, green: 0.78, blue: 0.82)
        case .bodian: return Color(red: 0.55, green: 0.36, blue: 0.96)
        case .kuwo: return Color(red: 1.00, green: 0.48, blue: 0.09)
        case .bilibili: return Color(red: 0.98, green: 0.45, blue: 0.60)
        case .apple: return Color(red: 0.98, green: 0.18, blue: 0.28) // Apple Music pink-red
        }
    }
}

/// Avatar stand-in when a platform gives no avatar URL. Apple Music is
/// the case that matters: MusicKit exposes no nickname or avatar, so the
/// account used to show a grey 「A」 that read as a broken profile. It now
/// carries the Apple Music mark — pink-red gradient with a white note —
/// and the same mark is used on the settings card, the home orbit
/// carousel and the sidebar, so every surface agrees. Other platforms
/// keep their brand-tinted initial.
struct AccountAvatarPlaceholder: View {
    let provider: MusicProvider
    let nickname: String
    let size: CGFloat

    var body: some View {
        if provider == .apple {
            ZStack {
                Circle().fill(LinearGradient(
                    colors: [Color(red: 0.98, green: 0.18, blue: 0.28),
                             Color(red: 0.99, green: 0.36, blue: 0.55)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        } else {
            ZStack {
                Circle().fill(provider.brandColor.opacity(0.14))
                Text(String(nickname.prefix(1)))
                    .font(.system(size: size * 0.40, weight: .semibold))
                    .foregroundStyle(provider.brandColor)
            }
            .frame(width: size, height: size)
        }
    }
}

/// Membership badge shared by the account card and the home info card.
/// Members get a filled brand capsule with a crown so the tier reads at
/// a glance （畅听VIP / 黑胶VIP / 订阅会员 all in one family); non-members
/// and unknown states keep the quiet grey pill, with the title itself
/// saying which state it is.
struct MembershipBadge: View {
    let title: String
    let provider: MusicProvider
    let isMember: Bool

    var body: some View {
        HStack(spacing: 3) {
            if isMember {
                Image(systemName: "crown.fill")
                    .font(.system(size: 9, weight: .bold))
            }
            Text(title)
                .font(.caption.weight(isMember ? .bold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isMember ? Color.white : Color.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background {
            if isMember {
                Capsule().fill(LinearGradient(
                    colors: [provider.brandColor,
                             provider.brandColor.opacity(0.72)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            } else {
                Capsule().fill(Color.secondary.opacity(0.10))
            }
        }
        .accessibilityLabel(title)
    }
}

/// Card face, kept restrained: a neutral adaptive surface with the brand
/// colour only as a soft corner glow and a hairline
/// rim. Current card gets a slightly stronger glow and rim.
struct AccountCardBackground: View {
    let color: Color
    let isCurrent: Bool
    var dashed = false
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let dark = colorScheme == .dark
        ZStack {
            shape.fill(dark ? Color(white: 0.16) : Color.white)
            shape.fill(RadialGradient(
                colors: [color.opacity(isCurrent ? (dark ? 0.30 : 0.20) : (dark ? 0.20 : 0.12)), .clear],
                center: .topLeading, startRadius: 0, endRadius: 150))
            shape.fill(LinearGradient(
                colors: [.white.opacity(dark ? 0.07 : 0.55), .clear],
                startPoint: .top, endPoint: .center))
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(dark ? 0.22 : 0.9),
                                        Color.primary.opacity(dark ? 0.18 : 0.10)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                style: StrokeStyle(lineWidth: isCurrent ? 1.2 : 0.8, dash: dashed ? [5, 4] : []))
        }
    }
}


/// Right-side card art (洋洋: 右边一大块空白加创意): a huge translucent
/// platform glyph watermark, a waveform whose bar heights are derived
/// deterministically from the account seed (each account gets its own
/// rhythm, stable across launches), and real detail lines. Restrained:
/// brand colour at low opacity, clipped to the card shape.
struct AccountCardArt: View {
    let provider: MusicProvider
    let seed: String
    let detail: String
    @Environment(\.colorScheme) private var colorScheme

    private var glyph: String {
        switch provider {
        case .netease: return "云"
        case .qq: return "Q"
        case .kugou: return "酷"
        case .qishui: return "汽"
        case .bodian: return "波"
        case .kuwo: return "我"
        case .bilibili: return "B"
        case .apple: return "A"
        }
    }

    /// FNV-1a over the seed -> 22 bar heights in 6...34.
    private var bars: [CGFloat] {
        var hash: UInt64 = 1469598103934665603
        var heights: [CGFloat] = []
        for index in 0..<22 {
            for byte in seed.utf8 {
                hash ^= UInt64(byte) &+ UInt64(index)
                hash &*= 1099511628211
            }
            heights.append(6 + CGFloat(hash % 29))
        }
        return heights
    }

    var body: some View {
        let brand = provider.brandColor
        let dark = colorScheme == .dark
        ZStack(alignment: .bottomTrailing) {
            Text(glyph)
                .font(.system(size: 132, weight: .black, design: .rounded))
                .foregroundStyle(brand.opacity(dark ? 0.16 : 0.10))
                .offset(x: 18, y: -22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            ZStack {
                ForEach([150, 112, 76], id: \.self) { diameter in
                    Circle().strokeBorder(brand.opacity(dark ? 0.14 : 0.09), lineWidth: 1.2)
                        .frame(width: CGFloat(diameter), height: CGFloat(diameter))
                }
                Circle().fill(brand.opacity(dark ? 0.20 : 0.14)).frame(width: 10, height: 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.trailing, 58)
            .padding(.bottom, 26)
            VStack(alignment: .trailing, spacing: 10) {
                Text(detail)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .lineSpacing(3)
                HStack(alignment: .center, spacing: 3) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { _, height in
                        Capsule()
                            .fill(LinearGradient(colors: [brand.opacity(0.85), brand.opacity(0.35)],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: 3.5, height: height)
                    }
                }
                .frame(height: 36)
            }
            .padding(.trailing, 22)
            .padding(.bottom, 40)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
        // 15fps is plenty for a 1.5s breathing dot; 30 only doubled
        // the wakeups while a validity check runs.
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !isPulsing)) { context in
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
            .confirmationDialog("删除此账号？", isPresented: Binding(get: { presentation.pendingRemoval != nil }, set: { if !$0 { presentation.pendingRemoval = nil } }), titleVisibility: .visible) {
                if let item = presentation.pendingRemoval {
                    Button("删除", role: .destructive) {
                        Task {
                            do { try await manager.remove(item) } catch { presentation.errorMessage = error.localizedDescription }
                            presentation.pendingRemoval = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { presentation.pendingRemoval = nil }
            } message: { Text("退出该账号在本机的登录并删除保存的登录凭证，之后可以重新登录。") }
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
