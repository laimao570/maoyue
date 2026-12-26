import SwiftUI

/// 设置页形态（洋洋视频对照）：分组大卡片（账号管理 / 外观、歌词与交互 /
/// 播放、音效与歌单 / 车载、耳机与锁屏 / 音源、存储与系统）、猫乐蓝
/// #1A6EE0 图标、右侧状态值 + 箭头、开关行带说明、左上快捷插件面板入口、
/// 顶部「完成」由呈现方（Home/Library/Search 的 sheet）提供。
/// 只重排呈现：原有设置项一项不丢，视频里猫乐没有的功能不放假入口。
struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @Environment(\.openDestination) private var openDestination
    @StateObject private var storageModel = StorageSpaceModel()
    @ObservedObject private var customSources = CustomSourceStore.shared
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
    #if os(iOS)
    @State private var showsQuickPanel = false
    #endif
    #if DEBUG
    @State private var showsOnboardingPreview = false
    #endif

    /// iPhone presents settings in a sheet with its own stack; Mac and iPad
    /// show them in the main content column and push shared destinations.
    private enum SettingsPage: Hashable {
        case licenses
        case storage
        case listeningReport
        case localSources
        case coverFlow
        case customSources
        case about
        #if os(iOS)
        case playbackAudio
        case playerAppearance
        case skylineLyrics
        #endif
    }

    private var usesMainColumn: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        true
        #endif
    }

    var body: some View {
        settingsForm
            .accessibilityIdentifier("settingsForm")
            .preferredColorScheme(settings.appearance.preferredColorScheme)
            #if os(iOS)
            .background {
                SettingsAppearanceOverride(colorScheme: settings.appearance.preferredColorScheme)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showsQuickPanel = true
                    } label: {
                        Image(systemName: "puzzlepiece.extension")
                            .foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel("快捷插件面板")
                }
            }
            .sheet(isPresented: $showsQuickPanel) {
                SettingsQuickPanelView()
            }
            #endif
    }

    private var settingsForm: some View {
        Form {
            Group {
                // 账号管理（卡片 + 添加/导出/导入，原样保留）
                MusicAccountsSection(presentation: accountsPresentation)
                #if DEBUG
                TemporarySettingsSection(showOnboarding: { showsOnboardingPreview = true })
                #endif

                // 外观、歌词与交互
                Section {
                    Picker(selection: $settings.appearance) {
                        ForEach(AppAppearance.allCases) { mode in
                            Label(mode.title, systemImage: mode.systemImage)
                                .tag(mode)
                        }
                    } label: {
                        SettingsRowLabel(icon: "paintbrush", title: "主题模式",
                                         subtitle: "跟随系统会根据设备外观自动切换浅色和深色主题。")
                    }
                    SettingsToggleRow(icon: "sparkles", title: "主界面环境背景",
                                      subtitle: "主界面背景随封面颜色变化。",
                                      isOn: $settings.showMainWindowAmbientBackground)
                    Picker(selection: $settings.progressBarStyle) {
                        ForEach(ProgressBarStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    } label: {
                        SettingsRowLabel(icon: "waveform", title: "进度条样式",
                                         subtitle: "十一版可选：镜影流光、繁星点阵、流光织锦、极光轻纱、鎏金一线、漫天星尘、霓虹双轨、墨金千山、冰晶菱光、虹彩琉璃、日月星辰。律动、高潮点与拖动进度不变。")
                    }
                    #if os(macOS)
                    SettingsToggleRow(icon: "text.bubble", title: "桌面歌词",
                                      subtitle: "在屏幕上悬浮显示当前歌词，可拖动调整位置",
                                      isOn: $settings.showDesktopLyrics)
                    if settings.showDesktopLyrics {
                        Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                            .tint(Theme.accent)
                    }
                    #endif
                    #if os(iOS)
                    navRow(.playerAppearance, icon: "play.rectangle",
                           title: "播放器界面", value: settings.playerBackgroundStyle.title)
                    navRow(.skylineLyrics, icon: "rectangle.landscape.rotate",
                           title: "全屏天际歌词", value: nil)
                    SettingsToggleRow(icon: "textformat", title: "歌词逐字跳动",
                                      subtitle: "关闭后歌词将整句提亮。",
                                      isOn: $settings.lyricsWordJumpEnabled)
                    SettingsToggleRow(icon: "play.tv", title: "播放页官方 MV 完整播放",
                                      subtitle: "已开启：播放页静音完整播放官方 MV，点按全屏可开声；关闭后不加载 MV，封面按动态封面设置显示。锁屏不挂 MV。",
                                      isOn: $settings.mvCoverEnabled)
                    if UIDevice.current.userInterfaceIdiom == .phone {
                    SettingsToggleRow(icon: "capsule", title: "底栏滚动自动收缩",
                                      subtitle: "向下滚动页面时底栏收缩成小胶囊，向上滚动或回到顶部展开。中央胶囊下滑也可手动收缩，收缩后上滑展开。",
                                      isOn: $settings.bottomBarScrollShrinkEnabled)
                    SettingsToggleRow(icon: "text.bubble", title: "底栏实时同步歌词",
                                      subtitle: "中央迷你播放胶囊第二行逐句显示当前歌词；关闭或当前无歌词时显示歌手。",
                                      isOn: $settings.bottomBarSyncedLyricsEnabled)
                    SettingsToggleRow(icon: "hand.tap", title: "双指长按打开快捷插件",
                                      subtitle: "在底栏区域双指长按打开快捷插件面板；本页左上角的快捷插件入口保留。",
                                      isOn: $settings.twoFingerLongPressQuickPanelEnabled)
                    }
                    #endif
                    navRow(.coverFlow, icon: "rectangle.stack",
                           title: "Cover Flow", value: nil)
                } header: {
                    SettingsGroupHeader("外观、歌词与交互")
                }

                // 播放、音效与歌单
                Section {
                    #if os(iOS)
                    navRow(.playbackAudio, icon: "speaker.wave.2",
                           title: "播放与音频", value: settings.audioQuality.displayName)
                    #endif
                    navRow(.listeningReport, icon: "chart.bar.xaxis",
                           title: "听歌报告", value: nil)
                    navRow(.localSources, icon: "externaldrive",
                           title: "本地与服务器", value: nil)
                } header: {
                    SettingsGroupHeader("播放、音效与歌单")
                }
                #if os(macOS)
                AutoMixSettingsSection()
                #endif

                // 车载、耳机与锁屏
                Section {
                    #if os(iOS)
                    SettingsToggleRow(icon: "airpodspro", title: "允许与其他应用同时播放",
                                      subtitle: "开启后，打开其他应用的音频不会打断正在播放的歌曲。但混音时系统不会把灵动岛和锁屏卡给猫乐，点按岛会打开别的软件；想要岛归猫乐请关闭此开关。",
                                      isOn: $settings.allowMixWithOtherApps)
                    LabeledContent {
                        Text(WidgetPublisher.isAvailable ? "可用 · 今日刷新 \(WidgetPublisher.reloadCountToday) 次" : "当前签名下不可用")
                            .foregroundStyle(.secondary)
                    } label: {
                        SettingsRowLabel(icon: "rectangle.on.rectangle", title: "桌面与锁屏小组件",
                                         subtitle: "长按桌面或锁屏添加「猫乐正在播放」小组件，显示封面与当前歌词。未签名 IPA 经部分签名工具重签后，App Group 可能被替换或移除，小组件会显示占位；巨魔（TrollStore）安装不受影响。")
                    }
                    SettingsInfoRow(icon: "car", title: "车载 CarPlay",
                                    subtitle: "CarPlay 需签名证书开通车载权限才会在车机上出现；未签名包直接装通常没有。锁屏与灵动岛显示在「播放器界面」里设置。")
                    Text("一键更新：设置 › 关于 › 检查更新。装有巨魔时自动安装新版；否则下载 IPA 后导入签名工具。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Text("iCloud 播放接力：在下方 iCloud 区开启同步并在各设备选同一个 iCloud Drive 文件夹，即可在设备间接续播放（需登录网易云）。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    #else
                    SettingsInfoRow(icon: "car", title: "车载与锁屏",
                                    subtitle: "iPhone 上 CarPlay 需签名证书开通车载权限；锁屏与灵动岛显示在 iPhone 设置里调整。")
                    #endif
                } header: {
                    SettingsGroupHeader("车载、耳机与锁屏")
                }

                // 音源、存储与系统
                Section {
                    SettingsToggleRow(icon: "antenna.radiowaves.left.and.right", title: "官方源",
                                      subtitle: "关闭：使用自定义音源\n开启：使用当前选中帐号的官方源。部分歌曲需官方会员。",
                                      isOn: $settings.enableOfficialSource)
                    Picker(selection: $settings.sourceChainOrder) {
                        ForEach(AudioSourceChainOrder.allCases) { order in
                            Text(order.title).tag(order)
                        }
                    } label: {
                        SettingsRowLabel(icon: "arrow.triangle.swap", title: "音源链顺序",
                                         subtitle: "官方、自定义与跨平台三档的尝试顺序；官方源关闭时只用自定义音源。")
                    }
                    navRow(.customSources, icon: "music.note.list",
                           title: "自定义音源", value: "\(customSources.sources.count) 个")
                    SongCacheControls(automaticLimitMB: automaticCacheLimitMB)
                    navRow(.storage, icon: "internaldrive", title: "存储详情",
                           value: storageModel.snapshot.map {
                               ByteCountFormatter.string(fromByteCount: $0.appBytes, countStyle: .file)
                           } ?? "—")
                    #if os(macOS)
                    NavigationLink(value: Destination.shortcuts) {
                        SettingsRowLabel(icon: "keyboard", title: "快捷键", subtitle: nil)
                    }
                    .pageFormNavigationRow()
                    #endif
                } header: {
                    SettingsGroupHeader("音源、存储与系统")
                }

                if account.provider == .netease { SyncSettingsSection() }

                // 关于收进二级页（洋洋定版）：主页只留一行入口，
                // 版本/更新/链接/致谢/许可证/免责声明都在二级页。
                Section {
                    navRow(.about, icon: "info.circle", title: "关于猫乐",
                           value: AppAboutInfo().version)
                } header: {
                    SettingsGroupHeader("关于")
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .tint(Theme.accent)
        #if os(iOS)
        .compatListSpacing(section: 20, horizontalContentMargin: 4)
        #endif
        .nativeTabBarScrolling()
        // Host presentations on the Form, never on a Section: iOS dismisses them when the List re-renders.
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        .storageSpaceHost(model: storageModel, automaticLimitMB: $automaticCacheLimitMB)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        #if DEBUG
        .sheet(isPresented: $showsOnboardingPreview) {
            OnboardingView(onDeclineDisclaimer: { showsOnboardingPreview = false },
                           onFinish: { showsOnboardingPreview = false })
        }
        #endif
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .about:
                Form {
                    if usesMainColumn {
                        AboutSections(licensesRoute: Destination.openSourceLicenses,
                                      showsDisclaimer: $showsDisclaimer)
                    } else {
                        AboutSections(licensesRoute: SettingsPage.licenses,
                                      showsDisclaimer: $showsDisclaimer)
                    }
                }
                .pageFormStyle()
                .tint(Theme.accent)
                .navigationTitle("关于猫乐")
                .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            case .licenses:
                OpenSourceLicensesView()
            case .listeningReport:
                ListeningReportView()
            case .localSources:
                LocalSourcesView()
            case .coverFlow:
                CoverFlowView()
            case .customSources:
                CustomSourcesView()
            case .storage:
                StorageSpaceDetailView(model: storageModel, pendingDeletion: $pendingStorageDeletion) {
                    openDestination(.downloaded)
                }
            #if os(iOS)
            case .playbackAudio:
                PlaybackAudioSettingsView()
            case .playerAppearance:
                PlayerAppearanceSettingsView()
            case .skylineLyrics:
                SkylineLyricsSettingsView()
            #endif
            }
        }
    }

    private func navRow(_ page: SettingsPage, icon: String, title: String, value: String?) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 12) {
                SettingsRowLabel(icon: icon, title: title, subtitle: nil)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .pageFormNavigationRow()
    }
}

// MARK: - 视频形态行组件（猫乐蓝图标、标题+说明、右侧状态值）

struct SettingsGroupHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Theme.accentGradient)
                .frame(width: 4, height: 20)
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)
        }
        .textCase(nil)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }
}

struct SettingsRowLabel: View {
    let icon: String
    let title: String
    let subtitle: String?
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Theme.accentGradient,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: Theme.accent.opacity(0.35), radius: 4, y: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

struct SettingsToggleRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsRowLabel(icon: icon, title: title, subtitle: subtitle)
        }
        .tint(Theme.accent)
    }
}

struct SettingsInfoRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    var body: some View {
        SettingsRowLabel(icon: icon, title: title, subtitle: subtitle)
    }
}

#if os(iOS)
/// 快捷插件面板（视频形态）：常用快捷入口 / 锁屏、灵动岛与车机 /
/// 快捷工具箱双列彩色小卡 / 维护与诊断。只放猫乐真实已有的功能与诊断，
/// 视频里没有对应功能的（K 歌、升降调、投屏、聚合漫游等）不放假入口。
struct SettingsQuickPanelView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var equalizer = SettingsManager.shared.equalizer
    @ObservedObject private var autoMix = SettingsManager.shared.autoMix
    @ObservedObject private var customSources = CustomSourceStore.shared
    @State private var ownershipDiagnostic = ""
    @State private var coverDiagnostic = ""
    @State private var cutDiagnostic = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        SkylineLyricsSettingsView()
                    } label: {
                        SettingsRowLabel(icon: "rectangle.landscape.rotate",
                                         title: "全屏天际歌词",
                                         subtitle: "横屏全屏歌词舞台，字号、常亮与背景在这里调。")
                    }
                    NavigationLink {
                        PlayerAppearanceSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(icon: "play.rectangle", title: "播放器界面", subtitle: nil)
                            Spacer(minLength: 8)
                            Text(settings.playerBackgroundStyle.title)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if account.provider == .netease {
                        Button {
                            dismiss()
                            openDestination(.songRecognition)
                        } label: {
                            SettingsRowLabel(icon: "waveform", title: "听歌识曲", subtitle: nil)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "moon.zzz")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 28, alignment: .center)
                        SleepTimerMenu(player: PlayerService.shared)
                    }
                } header: {
                    SettingsGroupHeader("常用快捷入口")
                } footer: {
                    Text("完整外观、播放、音源与锁屏设置均已统一归口至「设置」，这里仅保留高频随手开关与工具。")
                }

                Section {
                    SettingsToggleRow(icon: "text.bubble", title: "锁屏与灵动岛文字歌词",
                                      subtitle: "系统卡歌手行逐句显示当前歌词，歌名行不变；关闭则恢复显示歌手。",
                                      isOn: $settings.lockScreenLyricArtistEnabled)
                    SettingsToggleRow(icon: "airpodspro", title: "允许与其他应用同时播放",
                                      subtitle: "混音开启时系统不会把灵动岛和锁屏卡给猫乐；想要岛归猫乐请关闭。",
                                      isOn: $settings.allowMixWithOtherApps)
                    Button {
                        PlayerService.shared.reactivatePlaybackSession()
                        NowPlayingManager.shared.reassertOwnership(
                            elapsed: PlayerService.shared.progress,
                            rate: PlayerService.shared.isPlaying ? 1 : 0)
                        refreshDiagnostics()
                        ToastCenter.shared.show("已重新声明锁屏 / 灵动岛归属")
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28, alignment: .center)
                            Text("立即恢复锁屏 / 灵动岛播放显示")
                                .foregroundStyle(Theme.accent)
                                .fontWeight(.medium)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    SettingsGroupHeader("锁屏、灵动岛与车机")
                }

                Section {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)],
                              spacing: 12) {
                        toolboxCard(icon: "slider.horizontal.3", title: "专业音效",
                                    subtitle: equalizer.summary, tint: .purple) {
                            EqualizerSettingsView()
                        }
                        toolboxCard(icon: "arrow.triangle.swap", title: "自动混音",
                                    subtitle: autoMix.summary, tint: .orange) {
                            AutoMixSettingsView()
                        }
                        toolboxCard(icon: "music.note.list", title: "自定义音源",
                                    subtitle: "\(customSources.sources.count) 个 · 测速排序", tint: .teal) {
                            CustomSourcesView()
                        }
                        toolboxCard(icon: "speaker.wave.2", title: "播放与音频",
                                    subtitle: settings.audioQuality.displayName, tint: Theme.accent) {
                            PlaybackAudioSettingsView()
                        }
                        toolboxCard(icon: "chart.bar.xaxis", title: "听歌报告",
                                    subtitle: "时长统计", tint: .indigo) {
                            ListeningReportView()
                        }
                        toolboxCard(icon: "externaldrive", title: "本地与服务器",
                                    subtitle: "本地歌曲与服务器", tint: .green) {
                            LocalSourcesView()
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                } header: {
                    SettingsGroupHeader("快捷工具箱")
                }

                Section {
                    Button {
                        IOSUpdater.shared.check(interactive: true)
                    } label: {
                        SettingsRowLabel(icon: "arrow.down.circle", title: "检查更新", subtitle: nil)
                    }
                    .buttonStyle(.plain)
                    NavigationLink {
                        CustomSourcesView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(icon: "gauge.with.dots.needle.33percent",
                                             title: "自定义音源测速与排序", subtitle: nil)
                            Spacer(minLength: 8)
                            Text("\(customSources.sources.count) 个")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !ownershipDiagnostic.isEmpty {
                        SettingsInfoRow(icon: "capsule", title: "灵动岛归属诊断",
                                        subtitle: ownershipDiagnostic)
                    }
                    if !coverDiagnostic.isEmpty {
                        SettingsInfoRow(icon: "magnifyingglass", title: "动态封面最近查找结果",
                                        subtitle: coverDiagnostic)
                    }
                    if !cutDiagnostic.isEmpty {
                        SettingsInfoRow(icon: "timer", title: "切歌计时",
                                        subtitle: cutDiagnostic)
                    }
                } header: {
                    SettingsGroupHeader("维护与诊断")
                }
            }
            .formStyle(.grouped)
            .tint(Theme.accent)
            .navigationTitle("快捷插件面板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Theme.accent)
                        .fontWeight(.semibold)
                }
            }
            .onAppear { refreshDiagnostics() }
        }
        .preferredColorScheme(settings.appearance.preferredColorScheme)
    }

    private func refreshDiagnostics() {
        let ownership = NowPlayingManager.lastOwnershipDiagnostic
        let snapshot = NowPlayingManager.ownershipSnapshot()
        ownershipDiagnostic = [ownership, snapshot.isEmpty ? "" : "当前：\(snapshot)"]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        cutDiagnostic = CutTiming.lastReport
        coverDiagnostic = [MotionCoverStore.shared.lastDiagnostic,
                           OfficialDynamicCoverStore.shared.lastDiagnostic,
                           NowPlayingManager.lastLockDiagnostic,
                           NowPlayingManager.lockArtworkSnapshot()]
            .filter { !$0.isEmpty && $0 != "暂无记录" }
            .joined(separator: "\n")
    }

    private func toolboxCard<Destination: View>(
        icon: String, title: String, subtitle: String, tint: Color,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
#endif

#if os(iOS)
/// Drives the Settings sheet host's `overrideUserInterfaceStyle` directly.
/// SwiftUI's `.preferredColorScheme` doesn't reliably clear the override
/// when the value goes back to `nil` (follow system) inside a presented
/// sheet, so the sheet keeps the scheme it opened with. Setting the style
/// on the hosting-controller chain explicitly makes every transition take
/// effect live, including back to follow-system (`.unspecified`).
private struct SettingsAppearanceOverride: UIViewControllerRepresentable {
    var colorScheme: ColorScheme?

    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        let style: UIUserInterfaceStyle
        if colorScheme == .light {
            style = .light
        } else if colorScheme == .dark {
            style = .dark
        } else {
            style = .unspecified
        }
        var controller: UIViewController? = uiViewController.parent ?? uiViewController
        while let current = controller {
            current.overrideUserInterfaceStyle = style
            controller = current.parent
        }
    }
}
#endif
