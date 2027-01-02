import Combine
import SwiftUI

/// 设置页形态（洋洋视频对照）：分组大卡片（账号管理 / 外观、歌词与交互 /
/// 播放、音效与歌单 / 车载、耳机与锁屏 / 音源、存储与系统）、Meowlody 蓝
/// #1A6EE0 图标、右侧状态值 + 箭头、每行只留标题（解释点标题才浮现）、
/// 大标题默认全部折叠、没有箭头、点大标题才展开下方标题（最上面有说明）；三级文字各自对齐
/// （大标题一列、行标题一列、解释与行标题同列、右侧值一列）；
/// 左上快捷插件面板入口、
/// 顶部「完成」由呈现方（Home/Library/Search 的 sheet）提供。
/// 只重排呈现：原有设置项一项不丢，视频里Meowlody没有的功能不放假入口。
struct SettingsView: View {
    /// Phone tab （洋洋 2026-12-31): the search field moves up beside the
    /// 「设置」 title instead of sitting full-width under it. The tab host
    /// then skips its own title row and this view renders title + search.
    var showsPhoneTitleWithSearch = false
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @Environment(\.openDestination) private var openDestination
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var storageModel = StorageSpaceModel()
    @ObservedObject private var customSources = CustomSourceStore.shared
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
    @State private var settingsSearchText = ""
    @State private var forceExpandTokens: [String: Int] = [:]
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
        case sourcePriority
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
            .modifier(SettingsPhoneTitleSearch(
                isEnabled: showsPhoneTitleWithSearch,
                searchText: $settingsSearchText))
            .preferredColorScheme(settings.appearance.preferredColorScheme)
            #if os(iOS)
            .background {
                SettingsAppearanceOverride(colorScheme: settings.appearance.preferredColorScheme)
            }
            .toolbar {
                // No top buttons on the phone settings tab
                // （洋洋 2026-12-31); quick panel stays on iPad.
                if UIDevice.current.userInterfaceIdiom == .pad {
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
            }
            .sheet(isPresented: $showsQuickPanel) {
                SettingsQuickPanelView()
            }
            #endif
    }

    private var settingsForm: some View {
        Form {
            Group {
                // 最上面说明（洋洋定版）：大标题没有箭头，点标题即可展开/收起，
                // 说明放在最上面、外观、歌词与交互等大标题之前，先说清怎么点。
                // Phone: the hint lives under 「设置」 in the header
                // inset (see SettingsPhoneTitleSearch), not in a Form
                // section — the grouped white row background read as a
                // white罩 over the title row (洋洋 2026-12-31).
                if !showsPhoneTitleWithSearch {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("搜索设置", text: $settingsSearchText)
                                .textFieldStyle(.plain)
                                .autocorrectionDisabled()
                        }
                    }
                }
                if !settingsSearchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Section {
                        if settingsSearchResults.isEmpty {
                            Text("没有找到相关设置")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(settingsSearchResults, id: \.title) { entry in
                            if let page = entry.page {
                                NavigationLink {
                                    settingsDestination(page)
                                } label: {
                                    settingsSearchRow(entry)
                                }
                                .pageFormNavigationRow()
                            } else {
                                Button {
                                    forceExpandTokens[entry.section, default: 0] += 1
                                    settingsSearchText = ""
                                } label: {
                                    settingsSearchRow(entry)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } header: {
                        Text("搜索结果")
                    }
                }
                // 账号管理（卡片 + 添加/导出/导入，原样保留）
                MusicAccountsSection(presentation: accountsPresentation,
                                     forceExpandToken: forceExpandTokens["账号管理"] ?? 0)
                #if DEBUG
                TemporarySettingsSection(showOnboarding: { showsOnboardingPreview = true })
                #endif

                #if os(iOS)
                // 快捷插件并入设置列表（洋洋 2026-12-31）：放在账号管理与
                // 外观之间，格式与其它大标题一致，点开就是原来的插件面板；
                // 手机不再只有双指长按一个入口。
                SettingsCollapsibleSection("快捷插件", forceExpandToken: forceExpandTokens["快捷插件"] ?? 0) {
                    Button {
                        showsQuickPanel = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(icon: "puzzlepiece.extension", title: "快捷插件面板",
                                             subtitle: "常用快捷入口、快捷工具箱、维护与诊断都在里面。")
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                #endif

                // 外观、歌词与交互
                SettingsCollapsibleSection("外观、歌词与交互", forceExpandToken: forceExpandTokens["外观、歌词与交互"] ?? 0) {
                    HStack(spacing: 12) {
                        SettingsRowLabel(icon: "paintbrush", title: "主题模式",
                                         subtitle: "跟随系统会根据设备外观自动切换浅色和深色主题。")
                        Spacer(minLength: 8)
                        Picker("主题模式", selection: $settings.appearance) {
                            ForEach(AppAppearance.allCases) { mode in
                                Label(mode.title, systemImage: mode.systemImage)
                                    .tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                    }
                    SettingsToggleRow(icon: "sparkles", title: "主界面环境背景",
                                      subtitle: "主界面背景随封面颜色变化。",
                                      isOn: $settings.showMainWindowAmbientBackground)
                    HStack(spacing: 12) {
                        SettingsRowLabel(icon: "waveform", title: "进度条样式",
                                         subtitle: "七版可选：鎏金一线、日月星辰、流体胶囊、动态声波、律动波浪、高潮分段、光晕极光条。律动、高潮点与拖动进度不变。")
                        Spacer(minLength: 8)
                        Picker("进度条样式", selection: $settings.progressBarStyle) {
                            ForEach(ProgressBarStyle.allCases) { style in
                                Text(style.title).tag(style)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                    }
                    #if os(iOS)
                    HStack(spacing: 12) {
                        SettingsRowLabel(icon: "capsule.portrait", title: "胶囊过渡",
                                         subtitle: "点底部胶囊展开播放页、下拉收回的手感：\(settings.capsuleTransitionStyle.subtitle)")
                        Spacer(minLength: 8)
                        Picker("胶囊过渡", selection: $settings.capsuleTransitionStyle) {
                            ForEach(CapsuleTransitionStyle.allCases) { style in
                                Text(style.title).tag(style)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                    }
                    #endif
                    #if os(macOS)
                    SettingsToggleRow(icon: "text.bubble", title: "桌面歌词",
                                      subtitle: "在屏幕上悬浮显示当前歌词，可拖动调整位置",
                                      isOn: $settings.showDesktopLyrics)
                    if settings.showDesktopLyrics {
                        SettingsToggleRow(icon: "align.horizontal.center.fill", title: "桌面歌词水平居中",
                                          subtitle: nil,
                                          isOn: $settings.desktopLyricsCentered)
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
                    if UIDevice.current.userInterfaceIdiom == .phone {
                    SettingsToggleRow(icon: "capsule", title: "底栏滚动自动收起",
                                      subtitle: "上滑页面时标签栏收起，只留当前页、迷你播放胶囊和搜索；下滑或回到顶部展开主页、搜索、我的、设置。胶囊下滑也可手动收起，收起后上滑展开。",
                                      isOn: $settings.bottomBarScrollShrinkEnabled)
                    SettingsToggleRow(icon: "text.bubble", title: "底栏实时同步歌词",
                                      subtitle: "中央迷你播放胶囊第二行逐句显示当前歌词；关闭或当前无歌词时显示歌手。",
                                      isOn: $settings.bottomBarSyncedLyricsEnabled)
                    SettingsToggleRow(icon: "hand.tap", title: "双指长按打开快捷插件",
                                      subtitle: "在底栏区域双指长按打开快捷插件面板；上方「快捷插件」区也能打开。",
                                      isOn: $settings.twoFingerLongPressQuickPanelEnabled)
                    }
                    #endif
                    navRow(.coverFlow, icon: "rectangle.stack",
                           title: "Cover Flow", value: nil)
                }

                // 播放、音效与歌单
                SettingsCollapsibleSection("播放、音效与歌单", forceExpandToken: forceExpandTokens["播放、音效与歌单"] ?? 0) {
                    #if os(iOS)
                    navRow(.playbackAudio, icon: "speaker.wave.2",
                           title: "播放与音频", value: settings.audioQuality.displayName)
                    #endif
                    navRow(.listeningReport, icon: "chart.bar.xaxis",
                           title: "听歌报告", value: nil)
                    navRow(.localSources, icon: "externaldrive",
                           title: "本地与服务器", value: nil)
                }
                #if os(macOS)
                AutoMixSettingsSection()
                #endif

                // 车载、耳机与锁屏
                SettingsCollapsibleSection("车载、耳机与锁屏", forceExpandToken: forceExpandTokens["车载、耳机与锁屏"] ?? 0) {
                    #if os(iOS)
                    SettingsToggleRow(icon: "airpodspro", title: "允许与其他应用同时播放",
                                      subtitle: "开启后，打开其他应用的音频不会打断正在播放的歌曲。但混音时系统不会把灵动岛和锁屏卡给Meowlody，点按岛会打开别的软件；想要岛归Meowlody请关闭此开关。",
                                      isOn: $settings.allowMixWithOtherApps)
                    LabeledContent {
                        Text(WidgetPublisher.isAvailable ? "可用 · 今日刷新 \(WidgetPublisher.reloadCountToday) 次" : "当前签名下不可用")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                    } label: {
                        SettingsRowLabel(icon: "rectangle.on.rectangle", title: "桌面与锁屏小组件",
                                         subtitle: "长按桌面或锁屏添加「Meowlody正在播放」小组件，显示封面与当前歌词。未签名 IPA 经部分签名工具重签后，App Group 可能被替换或移除，小组件会显示占位；巨魔（TrollStore）安装不受影响。")
                    }
                    SettingsInfoRow(icon: "car", title: "车载 CarPlay",
                                    subtitle: "CarPlay 需签名证书开通车载权限才会在车机上出现；未签名包直接装通常没有。锁屏与灵动岛显示在「播放器界面」里设置。")
                    Text("一键更新：设置 › 关于 › 检查更新。装有巨魔时自动安装新版；否则下载 IPA 后导入签名工具。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, SettingsLayout.titleLeading)
                    Text("iCloud 播放接力：在下方 iCloud 区开启同步并在各设备选同一个 iCloud Drive 文件夹，即可在设备间接续播放（需登录网易云）。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, SettingsLayout.titleLeading)
                    #else
                    SettingsInfoRow(icon: "car", title: "车载与锁屏",
                                    subtitle: "iPhone 上 CarPlay 需签名证书开通车载权限；锁屏与灵动岛显示在 iPhone 设置里调整。")
                    #endif
                }

                // 音源、存储与系统
                SettingsCollapsibleSection("音源、存储与系统", forceExpandToken: forceExpandTokens["音源、存储与系统"] ?? 0) {
                    SettingsToggleRow(icon: "antenna.radiowaves.left.and.right", title: "官方源",
                                      subtitle: "开启：官方源与自定义/跨平台音源竞速，完整版优先、试听最后。\n关闭：先用自定义音源，找不到再用当前账号官方源兜底。部分歌曲需官方会员。",
                                      isOn: $settings.enableOfficialSource)
                    HStack(spacing: 12) {
                        SettingsRowLabel(icon: "arrow.triangle.swap", title: "音源链顺序",
                                         subtitle: "竞速优先顺序：排前面的先出发、同等音质优先胜出；官方源关闭时先用自定义音源、官方兜底。")
                        Spacer(minLength: 8)
                        Picker("音源链顺序", selection: $settings.sourceChainOrder) {
                            ForEach(AudioSourceChainOrder.allCases) { order in
                                Text(order.title).tag(order)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                    }
                    navRow(.customSources, icon: "music.note.list",
                           title: "自定义音源", value: "\(customSources.sources.count) 个")
                    navRow(.sourcePriority, icon: "arrow.up.arrow.down",
                           title: "音源优先级与开关", value: nil)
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
                }

                if account.provider == .netease { SyncSettingsSection() }

                // 关于收进二级页（洋洋定版）：主页只留一行入口，
                // 版本/更新/链接/致谢/许可证/免责声明都在二级页。
                SettingsCollapsibleSection("关于", forceExpandToken: forceExpandTokens["关于"] ?? 0) {
                    navRow(.about, icon: "info.circle", title: "关于 Meowlody",
                           value: AppAboutInfo().version)
                }

                // 注小字放最下面（洋洋 2027-01-02）：关于组之后的
                // 页脚，标题下不再放。
                Section {
                    Text("注：点大标题展开，再点收起；点行标题看解释。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .tint(Theme.accent)
        #if os(iOS)
        // 整页同底色（洋洋 2027-01-02）：去掉下方分组灰底，
        // 与上方标题栏一致，无色块分界；注小字移页脚后七组
        // 标题整体上挪到原注小字下方位置，空位收掉。
        .scrollContentBackground(showsPhoneTitleWithSearch ? .hidden : .automatic)
        .background {
            if showsPhoneTitleWithSearch {
                Theme.LikedMusic.background(colorScheme)
                    .ignoresSafeArea()
            }
        }
        .compatListSpacing(section: 14, horizontalContentMargin: 4)
        // Never negative: -18 pulled the first section header
        // （账号管理） up under the solid title inset and it vanished
        // again (洋洋 2027-01-03). Zero keeps titles up where the
        // removed hint was without covering the first group.
        .compatTopContentMargin(0)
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
            settingsDestination(page)
        }
    }

    @ViewBuilder
    private func settingsDestination(_ page: SettingsPage) -> some View {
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
                .navigationTitle("关于 Meowlody")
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
            case .sourcePriority:
                SourcePriorityView()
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

    private struct SettingsSearchEntry {
        let title: String
        let subtitle: String
        let section: String
        let page: SettingsPage?
        // Precomputed once when the index is built: searching used to
        // re-normalize and re-run pinyin transforms for every entry on
        // every keystroke.
        let normalizedTitle: String
        let normalizedSubtitle: String
        let normalizedSection: String
        let titlePinyin: String
        let titleInitials: String
        let subtitlePinyin: String
        let subtitleInitials: String
        let subtitleWords: [String]

        init(title: String, subtitle: String, section: String, page: SettingsPage?) {
            self.title = title
            self.subtitle = subtitle
            self.section = section
            self.page = page
            normalizedTitle = SettingsView.settingsSearchNormalize(title)
            normalizedSubtitle = SettingsView.settingsSearchNormalize(subtitle)
            normalizedSection = SettingsView.settingsSearchNormalize(section)
            titlePinyin = SettingsView.settingsSearchPinyin(title)
            titleInitials = SettingsView.settingsSearchInitials(title)
            subtitlePinyin = SettingsView.settingsSearchPinyin(subtitle)
            subtitleInitials = SettingsView.settingsSearchInitials(subtitle)
            subtitleWords = subtitle.split(whereSeparator: { $0.isWhitespace })
                .map { SettingsView.settingsSearchNormalize(String($0)) }
        }
    }

    private var settingsSearchIndex: [SettingsSearchEntry] { Self.settingsSearchCachedIndex }

    private static let settingsSearchCachedIndex: [SettingsSearchEntry] = buildSettingsSearchIndex()

    private static func buildSettingsSearchIndex() -> [SettingsSearchEntry] {
        // Every entry must land somewhere real: rows in this form expand
        // their section, rows in a sub-page open that sub-page. Entries
        // for settings that live outside Settings （睡眠定时/歌词翻译 in
        // the player page) and for the other platform are not listed,
        // because tapping them used to expand a section that does not
        // contain the setting at all.
        var entries: [SettingsSearchEntry] = [
            .init(title: "主题模式", subtitle: "跟随系统 浅色 深色", section: "外观、歌词与交互", page: nil),
            .init(title: "主界面环境背景", subtitle: "背景随封面颜色变化", section: "外观、歌词与交互", page: nil),
            .init(title: "进度条样式", subtitle: "鎏金一线 日月星辰 流体胶囊 动态声波 律动波浪 高潮分段 光晕极光条 律动 高潮点", section: "外观、歌词与交互", page: nil),
            .init(title: "胶囊过渡", subtitle: "液态绽放 丝滑飞入 轻盈淡入 展开 收回 动效", section: "外观、歌词与交互", page: nil),
            .init(title: "官方源", subtitle: "自定义音源 会员 试听", section: "音源、存储与系统", page: nil),
            .init(title: "音源链顺序", subtitle: "官方 自定义 跨平台 竞速", section: "音源、存储与系统", page: nil),
            .init(title: "歌曲缓存", subtitle: "缓存上限 存储空间 清理 预加载 Wi-Fi", section: "音源、存储与系统", page: nil),
            .init(title: "账号管理", subtitle: "添加账号 导出 导入 切换账号 会员", section: "账号管理", page: nil),
            .init(title: "快捷插件", subtitle: "快捷插件面板 工具箱 维护 诊断", section: "快捷插件", page: nil),
            .init(title: "检查更新", subtitle: "新版本 升级 更新公告 本版更新内容", section: "关于", page: .about),
        ]
        #if os(iOS)
        entries += [
            .init(title: "歌词逐字跳动", subtitle: "整句提亮", section: "外观、歌词与交互", page: nil),
            .init(title: "底栏滚动自动收缩", subtitle: "小胶囊", section: "外观、歌词与交互", page: nil),
            .init(title: "底栏实时同步歌词", subtitle: "迷你播放胶囊歌词", section: "外观、歌词与交互", page: nil),
            .init(title: "双指长按打开快捷插件", subtitle: "快捷插件面板", section: "外观、歌词与交互", page: nil),
            .init(title: "允许与其他应用同时播放", subtitle: "混音 灵动岛 锁屏卡", section: "车载、耳机与锁屏", page: nil),
            .init(title: "桌面与锁屏小组件", subtitle: "小组件 封面 歌词 刷新", section: "车载、耳机与锁屏", page: nil),
            .init(title: "车载 CarPlay", subtitle: "车机 锁屏 灵动岛", section: "车载、耳机与锁屏", page: nil),
            .init(title: "播放器界面", subtitle: "动态封面 锁屏大海报 背景样式", section: "外观、歌词与交互", page: .playerAppearance),
            .init(title: "锁屏大海报", subtitle: "锁屏自动全屏 息屏封面", section: "外观、歌词与交互", page: .playerAppearance),
            .init(title: "动态封面", subtitle: "官方动态 封面 合唱分列", section: "外观、歌词与交互", page: .playerAppearance),
            .init(title: "灵动岛", subtitle: "岛上歌词 锁屏卡 系统卡歌手行歌词", section: "车载、耳机与锁屏", page: .playerAppearance),
            .init(title: "歌词注音", subtitle: "罗马音 假名 译文", section: "外观、歌词与交互", page: .playerAppearance),
            .init(title: "全屏天际歌词", subtitle: "全屏歌词", section: "外观、歌词与交互", page: .skylineLyrics),
            .init(title: "播放与音频", subtitle: "音质 音效 均衡器", section: "播放、音效与歌单", page: .playbackAudio),
            .init(title: "音质与码率", subtitle: "无损 高品质 蜂窝网络音质", section: "播放、音效与歌单", page: .playbackAudio),
            .init(title: "音量控制", subtitle: "音量 声音大小", section: "播放、音效与歌单", page: .playbackAudio),
            .init(title: "均衡器", subtitle: "音效 EQ 自动混音", section: "播放、音效与歌单", page: .playbackAudio),
            .init(title: "交叉淡化", subtitle: "切歌过渡 自动混音 响度均衡 跳过静音", section: "播放、音效与歌单", page: .playbackAudio),
        ]
        #else
        entries += [
            .init(title: "桌面歌词", subtitle: "悬浮歌词 水平居中", section: "外观、歌词与交互", page: nil),
            .init(title: "车载与锁屏", subtitle: "CarPlay 车机", section: "车载、耳机与锁屏", page: nil),
        ]
        #endif
        entries += [
            .init(title: "Cover Flow", subtitle: "封面流", section: "外观、歌词与交互", page: .coverFlow),
            .init(title: "听歌报告", subtitle: "听歌统计", section: "播放、音效与歌单", page: .listeningReport),
            .init(title: "本地与服务器", subtitle: "本地音乐 WebDAV", section: "播放、音效与歌单", page: .localSources),
            .init(title: "自定义音源", subtitle: "导入脚本 插件源 测速", section: "音源、存储与系统", page: .customSources),
            .init(title: "音源优先级与开关", subtitle: "优先原属平台 官方 第三方 排序", section: "音源、存储与系统", page: .sourcePriority),
            .init(title: "存储详情", subtitle: "缓存 歌曲缓存 上限 清理", section: "音源、存储与系统", page: .storage),
            .init(title: "关于 Meowlody", subtitle: "版本 检查更新 致谢 许可证 更新公告", section: "关于", page: .about),
        ]
        return entries
    }

    // MARK: - 设置搜索匹配（拼音/首字母/同义词/模糊/错别字/标题优先/高亮）

    private static let settingsSynonyms: [[String]] = [
        ["锁屏", "息屏", "熄屏", "锁屏界面"],
        ["音质", "码率", "高品质", "无损"],
        ["缓存", "存储", "清理", "空间", "占内存"],
        ["歌词", "字幕", "译文", "翻译"],
        ["封面", "海报", "专辑图", "动态封面"],
        ["小组件", "桌面组件", "widget"],
        ["灵动岛", "岛"],
        ["账号", "账户", "登录", "登入"],
        ["音源", "插件", "脚本", "插件源"],
        ["主题", "外观", "深色", "浅色", "皮肤", "暗黑"],
        ["进度条", "播放条", "律动"],
        ["底栏", "底边栏", "导航栏", "胶囊"],
        ["均衡器", "eq", "音效"],
        ["音量", "声音大小"],
        ["更新", "版本", "升级", "新版"],
        ["车载", "carplay", "车机"],
        ["混音", "同时播放"],
        ["报告", "统计", "听歌时长"],
        ["本地", "服务器", "webdav"],
        ["关于", "致谢", "许可证", "开源"],
        ["全屏", "大海报"],
    ]

    private static func settingsSearchNormalize(_ text: String) -> String {
        // Full-width latin/digits and traditional characters match their
        // half-width / simplified forms (搜「ＷＩＤＧＥＴ」或「鎖屏」也能找到).
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformFullwidthHalfwidth, false)
        CFStringTransform(mutable, nil, "Hant-Hans" as CFString, false)
        return (mutable as String).lowercased()
            .filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    /// 全拼（去声调去空格），如「锁屏」→ "suoping"。
    private static func settingsSearchPinyin(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return settingsSearchNormalize(mutable as String)
    }

    /// 拼音首字母，如「锁屏大海报」→ "spdhb"。
    private static func settingsSearchInitials(_ text: String) -> String {
        text.map { char in
            let mutable = NSMutableString(string: String(char))
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
            return (mutable as String).first.map { String($0).lowercased() } ?? ""
        }.joined()
    }

    private static func settingsSearchIsSubsequence(_ needle: String, of haystack: String) -> Bool {
        var iterator = haystack.makeIterator()
        for char in needle {
            var found = false
            while let next = iterator.next() {
                if next == char { found = true; break }
            }
            if !found { return false }
        }
        return true
    }

    private static func settingsSearchEditDistance(_ a: String, _ b: String) -> Int {
        let aChars = Array(a), bChars = Array(b)
        if abs(aChars.count - bChars.count) > 2 { return 99 }
        var previous = Array(0...bChars.count)
        for i in 1...max(1, aChars.count) {
            var current = [i] + Array(repeating: 0, count: bChars.count)
            if !bChars.isEmpty {
                for j in 1...bChars.count {
                    current[j] = min(previous[j] + 1, current[j - 1] + 1,
                                     previous[j - 1] + (aChars[i - 1] == bChars[j - 1] ? 0 : 1))
                }
            }
            previous = current
        }
        return previous[bChars.count]
    }

    /// 单个词对一条设置的得分；0 = 不匹配。标题优先于解释，解释优先于分组；
    /// 同档内靠前命中、标题越短分越高，排序更贴合直觉。
    private func settingsSearchScore(term: String, entry: SettingsSearchEntry) -> Int {
        let query = Self.settingsSearchNormalize(term)
        guard !query.isEmpty else { return 0 }
        let title = entry.normalizedTitle
        let subtitle = entry.normalizedSubtitle
        if title == query { return 1000 }
        if title.hasPrefix(query) { return 920 - min(title.count, 40) }
        if let range = title.range(of: query) {
            let offset = title.distance(from: title.startIndex, to: range.lowerBound)
            return 840 - min(offset * 4, 60) - min(title.count, 30)
        }
        let isLatin = query.allSatisfy { $0.isASCII && $0.isLetter }
        if isLatin {
            if entry.titlePinyin.hasPrefix(query) { return 760 }
            if entry.titlePinyin.contains(query) { return 720 }
            if entry.titleInitials.hasPrefix(query) { return 700 }
            if entry.titleInitials.contains(query) { return 660 }
        }
        // 同义词：搜「息屏」也能找到「锁屏」，复合词替换后再比。
        // 单字同义词（岛）只在整词相等时用，避免到处误命中。
        for group in Self.settingsSynonyms {
            for word in group {
                let normalized = Self.settingsSearchNormalize(word)
                guard normalized.count > 1 || query == normalized,
                      query.contains(normalized) else { continue }
                for synonym in group {
                    let replaced = query.replacingOccurrences(
                        of: normalized, with: Self.settingsSearchNormalize(synonym))
                    if title.contains(replaced) { return 620 }
                    if subtitle.contains(replaced) { return 500 }
                }
            }
        }
        if subtitle.hasPrefix(query) || entry.subtitleWords.contains(query) { return 560 }
        if subtitle.contains(query) { return 520 }
        if isLatin {
            if entry.subtitlePinyin.contains(query) { return 460 }
            if entry.subtitleInitials.contains(query) { return 440 }
        }
        if entry.normalizedSection.contains(query) { return 400 }
        if query.count >= 2, Self.settingsSearchIsSubsequence(query, of: title) { return 340 }
        // 错别字容错：只比长度接近的词，差一两个字也算。
        let tolerance = query.count >= 4 ? 2 : 1
        for candidate in [title] + entry.subtitleWords
        where abs(candidate.count - query.count) <= tolerance {
            if Self.settingsSearchEditDistance(query, candidate) <= tolerance { return 300 }
        }
        if query.count >= 3, Self.settingsSearchIsSubsequence(query, of: subtitle) { return 240 }
        return 0
    }

    private var settingsSearchResults: [SettingsSearchEntry] {
        let terms = settingsSearchText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return [] }
        return settingsSearchIndex.enumerated()
            .compactMap { index, entry -> (entry: SettingsSearchEntry, score: Int, index: Int)? in
                var total = 0
                for term in terms {
                    let score = settingsSearchScore(term: term, entry: entry)
                    guard score > 0 else { return nil }
                    total += score
                }
                // Whole phrase (spaces removed) matching the title beats
                // the same words scattered across title/subtitle.
                if terms.count > 1 {
                    total += settingsSearchScore(term: terms.joined(), entry: entry) / 2
                }
                return (entry, total, index)
            }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
            .prefix(20)
            .map(\.entry)
    }

    /// 高亮标题/解释里命中的词（原词或同义词），拼音命中不高亮。
    private func settingsSearchHighlighted(_ text: String, font: Font) -> AttributedString {
        var attributed = AttributedString(text)
        let terms = settingsSearchText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var needles = terms
        for term in terms {
            for group in Self.settingsSynonyms
            where group.contains(where: { Self.settingsSearchNormalize($0) == Self.settingsSearchNormalize(term) }) {
                needles += group
            }
        }
        for needle in needles where !needle.isEmpty {
            var searchRange = text.startIndex..<text.endIndex
            while let range = text.range(of: needle, options: .caseInsensitive, range: searchRange) {
                if let lower = AttributedString.Index(range.lowerBound, within: attributed),
                   let upper = AttributedString.Index(range.upperBound, within: attributed) {
                    attributed[lower..<upper].foregroundColor = .accentColor
                    attributed[lower..<upper].font = font.weight(.bold)
                }
                searchRange = range.upperBound..<text.endIndex
            }
        }
        return attributed
    }

    private func settingsSearchRow(_ entry: SettingsSearchEntry) -> some View {
        HStack(spacing: 12) {
            SettingsRowIcon(icon: "magnifyingglass")
            VStack(alignment: .leading, spacing: 3) {
                Text(settingsSearchHighlighted(entry.title, font: .body))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(settingsSearchHighlighted(entry.subtitle, font: .footnote))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(entry.section)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
        }
    }

    private func navRow(_ page: SettingsPage, icon: String, title: String, value: String?) -> some View {
        // 直达链接不用 value 推送（洋洋 2027-01-02 真机：存储详情点按
        // 高亮不跳转）：手机底栏的 NavigationStack 路径类型是
        // [Destination]，SettingsPage 值推不进这条路径，点按只高亮；
        // 直达 destination 在类型路径栈与弹窗无类型栈里都能推。
        NavigationLink {
            settingsDestination(page)
        } label: {
            HStack(spacing: 12) {
                SettingsRowLabel(icon: icon, title: title, subtitle: nil)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                }
            }
        }
        .pageFormNavigationRow()
    }
}

// MARK: - 视频形态行组件（Meowlody 蓝图标、只留标题、点标题浮现解释、右侧状态值）

/// 设置页三级对齐的统一尺寸：大标题一列、行标题一列（图标 34 + 间距 13）、
/// 解释与行标题同列、右侧值（跟随系统 / 镜影流光这类）固定宽右对齐一列。
enum SettingsLayout {
    static let iconSize: CGFloat = 34
    static let iconSpacing: CGFloat = 13
    static var titleLeading: CGFloat { iconSize + iconSpacing }
    static let valueWidth: CGFloat = 136
}

/// 大标题可折叠分组：默认全部折叠，只露大标题一行；没有箭头，
/// 点大标题才展开下方各类标题，再点收起。展开/收起带弹簧动效：
/// 内容从标题下方淡入下滑、收起时淡出上收，标题按压时轻微缩放回弹。
/// 大标题左列全页一致对齐。
struct SettingsCollapsibleSection<Content: View>: View {
    let title: String
    /// Increment to expand once (settings search landing). It is a
    /// trigger, not a latch: the old Bool stayed true forever, so a
    /// section opened from search could never be collapsed again.
    var forceExpandToken = 0
    @State private var isExpanded = false
    @ViewBuilder var content: () -> Content

    init(_ title: String, forceExpandToken: Int = 0, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.forceExpandToken = forceExpandToken
        self.content = content
    }

    var body: some View {
        Section {
            if isExpanded {
                content()
                    .transition(.opacity)
            }
        } header: {
            Button {
                withAnimation(.easeOut(duration: 0.22)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Theme.accentGradient)
                        .frame(width: 4, height: isExpanded ? 24 : 20)
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(SettingsTitlePressStyle())
            .textCase(nil)
            .padding(.top, 6)
            .accessibilityLabel(title)
            .accessibilityHint(isExpanded ? "点按折叠" : "点按展开")
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")
        }
        .onChange(of: forceExpandToken) { token in
            if token > 0 {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    isExpanded = true
                }
            }
        }
    }
}

/// 标题按压动效：按下轻微缩小变淡、松手弹簧回弹，点标题有明确反馈。
struct SettingsTitlePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.7),
                       value: configuration.isPressed)
    }
}

/// 行首Meowlody 蓝图标块：所有行标题（主题模式、歌曲缓存、上限、同步等同一类）
/// 前面的图标一律用这一块——同尺寸、同蓝底、同白字重，行标题因此同列对齐。
struct SettingsRowIcon: View {
    let icon: String
    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 16, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.white)
            .frame(width: SettingsLayout.iconSize, height: SettingsLayout.iconSize)
            .background(Theme.accentGradient,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Theme.accent.opacity(0.35), radius: 4, y: 2)
            .accessibilityHidden(true)
    }
}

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

/// 解释聚焦中心：同一时间只浮起一行解释。点开新的一行，上一行自动收起，
/// 其余行变淡，眼睛只看浮起的这一行，整页不乱。
@MainActor
final class SettingsExplanationFocus: ObservableObject {
    static let shared = SettingsExplanationFocus()
    @Published var activeID: String?
    private init() {}
}

/// 解释逐字点亮：像歌词逐字亮起一样，字一个一个从淡变亮；
/// 减弱动态效果时整段直接显示，不逐字。
struct SettingsExplanationText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var litCount = 0

    var body: some View {
        let characters = Array(text)
        return characters.indices.reduce(Text("")) { partial, index in
            partial + Text(String(characters[index]))
                .foregroundColor(index < litCount
                                 ? Theme.accentDeep
                                 : Color.secondary.opacity(0.4))
        }
        .font(.footnote)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeOut(duration: 0.12), value: litCount)
        .accessibilityLabel(text)
        .task {
            if reduceMotion {
                litCount = characters.count
                return
            }
            // 整段约 1.2 秒点亮完，长解释自动加快，不拖沓。
            let interval = min(0.035, 1.2 / Double(max(characters.count, 1)))
            for index in 1...max(characters.count, 1) {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                litCount = index
            }
        }
    }
}

/// 设置行只显示标题；有解释的行标题旁带 ⓘ，点标题解释才在标题下浮现，
/// 再点收起。浮现特效是磁吸浮起加逐字点亮：这一行轻轻浮起成一张卡
/// （淡蓝底、描边、阴影、微微放大），其他行变淡，解释逐字点亮；
/// 同一时间只浮起一行。解释默认不占版面，设置页只剩一列标题，清爽好找；
/// 开关、选择器、箭头在行右侧照常操作，点标题不会误触它们。
struct SettingsRowLabel: View {
    let icon: String
    let title: String
    let subtitle: String?
    @State private var showsExplanation = false
    @ObservedObject private var focus = SettingsExplanationFocus.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var focusID: String { title + "|" + (subtitle ?? "") }
    private var isDimmed: Bool {
        guard let activeID = focus.activeID else { return false }
        return activeID != focusID && !showsExplanation
    }

    var body: some View {
        HStack(spacing: SettingsLayout.iconSpacing) {
            SettingsRowIcon(icon: icon)
            VStack(alignment: .leading, spacing: 3) {
                if let subtitle, !subtitle.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil
                                      : .spring(response: 0.42, dampingFraction: 0.82)) {
                            showsExplanation.toggle()
                            focus.activeID = showsExplanation ? focusID : nil
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Image(systemName: showsExplanation ? "info.circle.fill" : "info.circle")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SettingsTitlePressStyle())
                    .accessibilityLabel(title)
                    .accessibilityHint(showsExplanation ? "点按收起解释" : "点按查看解释")
                    if showsExplanation {
                        SettingsExplanationText(text: subtitle)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                } else {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(.vertical, 3)
        // 磁吸浮起：浮起成卡只用背景与缩放，不改布局尺寸，行列对齐不串。
        .background {
            if showsExplanation {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.accent.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.accent.opacity(0.28), lineWidth: 1)
                    )
                    .shadow(color: Theme.accent.opacity(0.22), radius: 10, y: 4)
                    .padding(.horizontal, -10)
                    .padding(.vertical, -7)
                    .transition(.opacity)
            }
        }
        .scaleEffect(showsExplanation && !reduceMotion ? 1.015 : 1, anchor: .leading)
        .opacity(isDimmed ? 0.45 : 1)
        .zIndex(showsExplanation ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82),
                   value: showsExplanation)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isDimmed)
        .onChange(of: focus.activeID) { activeID in
            // 别的行浮起时，这一行自动收起，同一时间只开一行。
            if showsExplanation, activeID != focusID {
                withAnimation(reduceMotion ? nil
                              : .spring(response: 0.42, dampingFraction: 0.82)) {
                    showsExplanation = false
                }
            }
        }
        .onDisappear {
            if focus.activeID == focusID { focus.activeID = nil }
        }
    }
}


struct SettingsToggleRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 12) {
            SettingsRowLabel(icon: icon, title: title, subtitle: subtitle)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(Theme.accent)
        }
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
/// 快捷工具箱双列彩色小卡 / 维护与诊断。只放Meowlody真实已有的功能与诊断，
/// 视频里没有对应功能的（K 歌、升降调、投屏、聚合漫游等）不放假入口。
struct SettingsQuickPanelView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var equalizer = SettingsManager.shared.equalizer
    @ObservedObject private var autoMix = SettingsManager.shared.autoMix
    @ObservedObject private var customSources = CustomSourceStore.shared
    @State private var performanceLogEnabled = PerformanceLog.shared.isEnabled
    @State private var performanceLogCount = PerformanceLog.shared.entries.count
    @State private var toolboxDestination: ToolboxDestination?
    @State private var showsSkylineLyrics = false
    @State private var selectedDiagnostic: DiagnosticKind?
    @State private var ownershipDiagnostic = ""
    @State private var coverDiagnostic = ""
    @State private var cutDiagnostic = ""
    @State private var rhythmDiagnostic = ""

    var body: some View {
        NavigationStack {
            Form {
                SettingsCollapsibleSection("常用快捷入口") {
                    HStack(spacing: 12) {
                        SettingsRowLabel(icon: "rectangle.landscape.rotate",
                                         title: "全屏天际歌词",
                                         subtitle: "横屏全屏歌词舞台，字号、常亮与背景在这里调。")
                        Spacer(minLength: 8)
                        Button {
                            showsSkylineLyrics = true
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开全屏天际歌词设置")
                    }
                    NavigationLink {
                        PlayerAppearanceSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(icon: "play.rectangle", title: "播放器界面", subtitle: nil)
                            Spacer(minLength: 8)
                            Text(settings.playerBackgroundStyle.title)
                                .foregroundStyle(.secondary)
                                .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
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
                    HStack(spacing: SettingsLayout.iconSpacing) {
                        SettingsRowIcon(icon: "moon.zzz")
                        SleepTimerMenu(player: PlayerService.shared, titleOnly: true)
                        Spacer(minLength: 8)
                    }
                    Text("完整外观、播放、音源与锁屏设置均已统一归口至「设置」，这里仅保留高频随手开关与工具。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.leading, SettingsLayout.titleLeading)
                }

                SettingsCollapsibleSection("锁屏、灵动岛与车机") {
                    SettingsToggleRow(icon: "text.bubble", title: "锁屏与灵动岛文字歌词",
                                      subtitle: "系统卡歌手行逐句显示当前歌词，歌名行不变；关闭则恢复显示歌手。",
                                      isOn: $settings.lockScreenLyricArtistEnabled)
                    SettingsToggleRow(icon: "airpodspro", title: "允许与其他应用同时播放",
                                      subtitle: "混音开启时系统不会把灵动岛和锁屏卡给Meowlody；想要岛归Meowlody请关闭。",
                                      isOn: $settings.allowMixWithOtherApps)
                    Button {
                        PlayerService.shared.reactivatePlaybackSession()
                        NowPlayingManager.shared.reassertOwnership(
                            elapsed: PlayerService.shared.progress,
                            rate: PlayerService.shared.isPlaying ? 1 : 0)
                        refreshDiagnostics()
                        ToastCenter.shared.show("已重新声明锁屏 / 灵动岛归属")
                    } label: {
                        SettingsRowLabel(icon: "arrow.triangle.2.circlepath",
                                         title: "立即恢复锁屏 / 灵动岛播放显示", subtitle: nil)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                SettingsCollapsibleSection("快捷工具箱") {
                    // 定高双列行（不用 LazyVGrid）：六张卡挤在 Form 同一行里时，
                    // 每张卡的 NavigationLink 会被列表加箭头挤掉标题宽度（字截断成
                    // 「专业…」），且同行多个 NavigationLink 点按互相串、跳转乱跳。
                    // 改为普通 Button + 单一导航目标：
                    // 点哪张进哪张、无箭头挤字、行高固定不跳。
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            toolboxCard(icon: "slider.horizontal.3", title: "专业音效",
                                        subtitle: equalizer.summary, tint: .purple,
                                        destination: .equalizer)
                            toolboxCard(icon: "arrow.triangle.swap", title: "自动混音",
                                        subtitle: autoMix.summary, tint: .orange,
                                        destination: .autoMix)
                        }
                        HStack(spacing: 12) {
                            toolboxCard(icon: "music.note.list", title: "自定义音源",
                                        subtitle: "\(customSources.sources.count) 个 · 测速排序", tint: .teal,
                                        destination: .customSources)
                            toolboxCard(icon: "speaker.wave.2", title: "播放与音频",
                                        subtitle: settings.audioQuality.displayName, tint: Theme.accent,
                                        destination: .playbackAudio)
                        }
                        HStack(spacing: 12) {
                            toolboxCard(icon: "chart.bar.xaxis", title: "听歌报告",
                                        subtitle: "时长统计", tint: .indigo,
                                        destination: .listeningReport)
                            toolboxCard(icon: "externaldrive", title: "本地与服务器",
                                        subtitle: "本地歌曲与服务器", tint: .green,
                                        destination: .localSources)
                        }
                    }
                    .padding(.vertical, 4)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                SettingsCollapsibleSection("维护与诊断") {
                    NavigationLink { DataBackupView() } label: {
                        SettingsRowLabel(icon: "externaldrive.badge.timemachine", title: "数据导出与导入", subtitle: nil)
                    }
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
                                .frame(width: SettingsLayout.valueWidth, alignment: .trailing)
                        }
                    }
                    // 三项诊断各开二级菜单：维护区只留一行入口（标题加首行摘要），
                    // 完整多行诊断文本点开进二级页看，不再把长文本摊在维护区里；
                    // 没记录时入口也常驻，点开显示「暂无记录」。
                    diagnosticLink(.ownership, preview: ownershipDiagnostic)
                    diagnosticLink(.cover, preview: coverDiagnostic)
                    diagnosticLink(.cut, preview: cutDiagnostic)
                    diagnosticLink(.rhythm, preview: rhythmDiagnostic)
                    // 性能记录默认关：关时不启动帧监测、不写盘；
                    // 打开后只在本机记切页/胶囊耗时、掉帧、内存
                    // 警告与最后操作，可点开查看与导出，不上传。
                    SettingsToggleRow(icon: "waveform.path.ecg", title: "性能记录",
                                      subtitle: "默认关。打开后在本机记录切页、胶囊展开耗时、掉帧和内存警告，卡退后能看最后操作；不上传。",
                                      isOn: Binding(get: { performanceLogEnabled },
                                                    set: { performanceLogEnabled = $0
                                                           PerformanceLog.shared.setEnabled($0) }))
                    NavigationLink {
                        PerformanceLogView()
                    } label: {
                        HStack(spacing: 12) {
                            SettingsRowLabel(icon: "list.bullet.rectangle", title: "查看性能记录",
                                             subtitle: performanceLogCount == 0
                                                ? "暂无记录"
                                                : "共 \(performanceLogCount) 条，可导出")
                            Spacer(minLength: 8)
                        }
                    }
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
            .onAppear {
                refreshDiagnostics()
                // 不观察 PerformanceLog（每条记录发布都会重渲染
                // 整个面板堵点按，1.5.2 设置点不开）；打开时快照一次。
                PerformanceLog.shared.refreshFromDisk()
                performanceLogEnabled = PerformanceLog.shared.isEnabled
                performanceLogCount = PerformanceLog.shared.entries.count
            }
            // iOS 16 没有 navigationDestination(item:)（iOS 17+），
            // 用 isPresented 绑定可选目标代替，点哪张进哪张不变。
            .navigationDestination(isPresented: Binding(
                get: { toolboxDestination != nil },
                set: { if !$0 { toolboxDestination = nil } }
            )) {
                if let destination = toolboxDestination {
                    switch destination {
                    case .equalizer: EqualizerSettingsView()
                    case .autoMix: AutoMixSettingsView()
                    case .customSources: CustomSourcesView()
                    case .playbackAudio: PlaybackAudioSettingsView()
                    case .listeningReport: ListeningReportView()
                    case .localSources: LocalSourcesView()
                    }
                }
            }
            .navigationDestination(isPresented: $showsSkylineLyrics) {
                SkylineLyricsSettingsView()
            }
            .navigationDestination(isPresented: Binding(
                get: { selectedDiagnostic != nil },
                set: { if !$0 { selectedDiagnostic = nil } }
            )) {
                if let kind = selectedDiagnostic {
                    DiagnosticDetailView(kind: kind)
                }
            }
        }
        .preferredColorScheme(settings.appearance.preferredColorScheme)
    }

    @MainActor
    private func refreshDiagnostics() {
        ownershipDiagnostic = DiagnosticKind.ownership.currentText
        coverDiagnostic = DiagnosticKind.cover.currentText
        cutDiagnostic = DiagnosticKind.cut.currentText
        rhythmDiagnostic = DiagnosticKind.rhythm.currentText
    }

    private func diagnosticLink(_ kind: DiagnosticKind, preview: String) -> some View {
        // 点标题浮现首行摘要，点右侧箭头进二级页看完整诊断，互不误触。
        HStack(spacing: 12) {
            SettingsRowLabel(icon: kind.icon, title: kind.title,
                             subtitle: kind.previewText(preview))
            Spacer(minLength: 8)
            Button {
                selectedDiagnostic = kind
            } label: {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开\(kind.title)")
        }
    }

    /// 维护与诊断三项：各自一个二级菜单页。
    private enum DiagnosticKind: String, Identifiable {
        case ownership, cover, cut, rhythm

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ownership: return "灵动岛归属诊断"
            case .cover: return "动态封面最近查找结果"
            case .cut: return "切歌计时"
            case .rhythm: return "律动电平诊断"
            }
        }

        var icon: String {
            switch self {
            case .ownership: return "capsule"
            case .cover: return "magnifyingglass"
            case .cut: return "timer"
            case .rhythm: return "waveform"
            }
        }

        /// 二级页打开时现取最新诊断，不用维护区打开时的旧快照。
        /// 两个封面 store 的 lastDiagnostic 是主线程隔离的，
        /// 这里标 @MainActor，调用方（维护区刷新、二级页 onAppear）都在主线程。
        @MainActor
        var currentText: String {
            switch self {
            case .ownership:
                let snapshot = NowPlayingManager.ownershipSnapshot()
                return [NowPlayingManager.lastOwnershipDiagnostic,
                        snapshot.isEmpty ? "" : "当前：\(snapshot)"]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            case .cover:
                return [MotionCoverStore.shared.lastDiagnostic,
                        OfficialDynamicCoverStore.shared.lastDiagnostic,
                        NowPlayingManager.lastLockDiagnostic,
                        NowPlayingManager.lockArtworkSnapshot()]
                    .filter { !$0.isEmpty && $0 != "暂无记录" }
                    .joined(separator: "\n")
            case .cut:
                return CutTiming.lastReport
            case .rhythm:
                let spectrum = AudioSpectrum.shared
                let bands = (0..<AudioSpectrum.backgroundBandCount)
                    .map { String(format: "%.2f",
                                  spectrum.backgroundLevel(at: $0)) }
                    .joined(separator: " / ")
                return "采样：\(spectrum.tapState == .tapped ? "已接入" : "未接入")，"
                    + "有声音：\(spectrum.isLive ? "是" : "否")\n"
                    + "六段电平：\(bands)\n"
                    + "放歌时点开看：数值随声音跳动即律动正常；"
                    + "一直 0.00 说明没采到声音。"
            }
        }

        /// 维护区入口只露首行摘要，太长截断，行高不被长文本撑开。
        func previewText(_ text: String) -> String {
            let firstLine = text.split(separator: "\n").first.map(String.init) ?? ""
            if firstLine.isEmpty { return "暂无记录，点开查看" }
            return firstLine.count > 26 ? String(firstLine.prefix(26)) + "…" : firstLine
        }
    }

    /// 性能记录二级页：开关、导出、清空与记录列表（新到旧）。
    private struct PerformanceLogView: View {
        @ObservedObject private var performanceLog = PerformanceLog.shared
        @State private var exportURL: URL?
        @State private var confirmsClear = false

        var body: some View {
            Form {
                Section {
                    SettingsToggleRow(icon: "waveform.path.ecg", title: "性能记录",
                                      subtitle: "默认关。打开后在本机记录，关时不监测、不写盘。",
                                      isOn: Binding(get: { performanceLog.isEnabled },
                                                    set: { performanceLog.setEnabled($0) }))
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            SettingsRowLabel(icon: "square.and.arrow.up", title: "导出性能记录",
                                             subtitle: "生成文本文件，可发给开发者排查卡顿卡退")
                        }
                    }
                    Button(role: .destructive) {
                        confirmsClear = true
                    } label: {
                        SettingsRowLabel(icon: "trash", title: "清空记录", subtitle: nil)
                    }
                    .buttonStyle(.plain)
                    .disabled(performanceLog.entries.isEmpty)
                } header: {
                    SettingsGroupHeader("性能记录")
                } footer: {
                    Text("切页与胶囊耗时为状态变更到下一帧的首帧耗时；掉帧为实测帧间隔汇总。记录只存本机，不上传。")
                }
                Section {
                    if performanceLog.entries.isEmpty {
                        Text("暂无记录。打开上面的开关，用一阵再回来查看。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(performanceLog.entries.reversed())) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entryLine(entry))
                                    .font(.footnote.monospaced())
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                } header: {
                    SettingsGroupHeader("记录（共 \(performanceLog.entries.count) 条）")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("性能记录")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                performanceLog.refreshFromDisk()
                exportURL = performanceLog.makeExportFile()
            }
            .onChange(of: performanceLog.entries.count) { _ in
                exportURL = performanceLog.makeExportFile()
            }
            .confirmationDialog("清空全部性能记录？", isPresented: $confirmsClear,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    performanceLog.clear()
                    exportURL = performanceLog.makeExportFile()
                }
                Button("取消", role: .cancel) {}
            }
        }

        private func entryLine(_ entry: PerformanceLog.Entry) -> String {
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm:ss"
            var line = "[\(formatter.string(from: entry.date))] \(entry.kind) · \(entry.detail)"
            if let durationMS = entry.durationMS {
                line += String(format: " · %.1f ms", durationMS)
            }
            return line
        }
    }

    /// 诊断二级页：完整多行文本，可长按选中复制；没记录显示「暂无记录」。
    private struct DiagnosticDetailView: View {
        let kind: DiagnosticKind
        @State private var text = ""

        var body: some View {
            Form {
                Section {
                    Text(text.isEmpty ? "暂无记录" : text)
                        .font(.footnote.monospaced())
                        .foregroundStyle(text.isEmpty ? Color.secondary : Color.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    SettingsGroupHeader(kind.title)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { text = kind.currentText }
        }
    }

    private enum ToolboxDestination: String, Hashable, Identifiable {
        case equalizer, autoMix, customSources, playbackAudio, listeningReport, localSources
        var id: String { rawValue }
    }

    private func toolboxCard(
        icon: String, title: String, subtitle: String, tint: Color,
        destination: ToolboxDestination
    ) -> some View {
        Button {
            toolboxDestination = destination
        } label: {
            VStack(alignment: .leading, spacing: 8) {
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
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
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


/// Phone settings header （洋洋 2026-12-31): 「设置」 title on the left,
/// the settings search field as a capsule on its right, same row and
/// same metrics as the other tabs' 34pt title row. Off (iPad / Mac /
/// sheet presentations) the form keeps its own full-width search row.
private struct SettingsPhoneTitleSearch: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    #if os(iOS)
    /// Same scroll-hide behaviour as the other three tabs
    /// （洋洋 2027-01-02); the Form feeds it via nativeTabBarScrolling.
    @StateObject private var headerTracker = BottomBarShrinkTracker()
    @FocusState private var searchFocused: Bool
    #endif

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if isEnabled {
            content
                .environment(\.appHeaderScrollTracker, headerTracker)
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    // 上滑暂时隐藏标题+搜索+注小字整条，下滑或回
                    // 顶部恢复；此前这条没有底色，滚动内容直接透
                    // 出来与注小字重叠（1.5.4 只给其他三页加了
                    // 实底，漏了设置）。有搜索文字时不隐藏，免得
                    // 正在输入的搜索框消失。
                    ScrollHidingTopHeader(tracker: headerTracker,
                                          forceVisible: !searchText.isEmpty,
                                          // 输入时双击顶部不抢搜索框焦点
                                          doubleTapEnabled: !searchFocused) {
                    // Hint under 「设置」, no white罩 background
                    // (洋洋 2026-12-31: 小字放设置下面、前面加注：、
                    // 去掉白色背景罩; 2027-01-02: 注小字再往下移
                    // 约 14pt 拉开与标题/搜索框的间距, 搜索框不动,
                    // 标题栏随之增高, 不挤下面的快捷插件).
                    HStack(alignment: .center, spacing: 12) {
                        Text("设置")
                            .font(.system(size: 34, weight: .bold))
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        searchCapsule
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                    }
                }
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if os(iOS)
    private var searchCapsule: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索设置", text: $searchText)
                .focused($searchFocused)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: 230)
        .frame(height: 38)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.75))
    }
    #endif
}
