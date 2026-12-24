import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @Environment(\.openDestination) private var openDestination
    @StateObject private var storageModel = StorageSpaceModel()
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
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
            // The iPhone settings sheet is hosted by its own view
            // controller, so the root `.preferredColorScheme` (IOSMainWindow)
            // does not reach it live: switching the theme changed the pages
            // behind the sheet, but the sheet itself stayed on the scheme
            // it opened with until it was closed and reopened. Applying it
            // here makes the sheet own the override and follow theme
            // changes immediately. Harmless on Mac/iPad, where the window
            // already applies the same value.
            .preferredColorScheme(settings.appearance.preferredColorScheme)
            #if os(iOS)
            // The modifier above still doesn't reliably *clear* the
            // override when the value goes back to `nil` (follow system):
            // switching from a fixed theme to follow-system leaves the
            // sheet on the scheme it opened with. Same class of bug as
            // macOS #94, where the native chrome is driven via
            // `NSApp.appearance` instead — so drive the sheet host's
            // `overrideUserInterfaceStyle` explicitly as well. The two
            // agree on the value, so they can't fight; this one just
            // guarantees the reset to `.unspecified` actually lands.
            .background {
                SettingsAppearanceOverride(colorScheme: settings.appearance.preferredColorScheme)
            }
            #endif
    }

    private var settingsForm: some View {
        Form {
            Group {
                MusicAccountsSection(presentation: accountsPresentation)
                #if DEBUG
                TemporarySettingsSection(showOnboarding: { showsOnboardingPreview = true })
                #endif
                #if os(macOS)

                AutoMixSettingsSection()
                #endif

                Section("音源") {
                    Toggle("官方源", isOn: $settings.enableOfficialSource)
                    Text("关闭：使用自定义音源\n开启：使用当前选中帐号的官方源")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Text("部分歌曲需官方会员")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Picker("音源链顺序", selection: $settings.sourceChainOrder) {
                        ForEach(AudioSourceChainOrder.allCases) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    Text("官方、自定义与跨平台三档的尝试顺序；官方源关闭时只用自定义音源。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    NavigationLink(value: SettingsPage.customSources) {
                        Label("自定义音源", systemImage: "music.note.list")
                    }
                    .pageFormNavigationRow()
                }

                #if os(macOS)
                Section("外观") {
                    Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                    if settings.showDesktopLyrics {
                        Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                    }
                    Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                #endif

                Section("主题模式") {
                    Picker("主题模式", selection: $settings.appearance) {
                        ForEach(AppAppearance.allCases) { mode in
                            Label(mode.title, systemImage: mode.systemImage)
                                .tag(mode)
                        }
                    }
                    Text("跟随系统会根据设备外观自动切换浅色和深色主题。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Toggle("主界面环境背景", isOn: $settings.showMainWindowAmbientBackground)
                    Text("主界面背景随封面颜色变化。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                #if os(iOS)
                Section("播放") {
                    NavigationLink(value: SettingsPage.playbackAudio) {
                        Label("播放与音频", systemImage: "speaker.wave.2")
                    }
                    .pageFormNavigationRow()
                    NavigationLink(value: SettingsPage.playerAppearance) {
                        Label("播放器界面", systemImage: "paintbrush")
                    }
                    .pageFormNavigationRow()
                    NavigationLink(value: SettingsPage.skylineLyrics) {
                        Label("全屏天际歌词", systemImage: "rectangle.landscape.rotate")
                    }
                    .pageFormNavigationRow()
                    Toggle("歌词逐字跳动", isOn: $settings.lyricsWordJumpEnabled)
                    Text("关闭后歌词将整句提亮。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Toggle("允许与其他应用同时播放", isOn: $settings.allowMixWithOtherApps)
                    Text("开启后，打开其他应用的音频不会打断正在播放的歌曲。但混音时系统不会把灵动岛和锁屏卡给猫乐，点按岛会打开别的软件；想要岛归猫乐请关闭此开关。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                #endif

                Section {
                    NavigationLink(value: SettingsPage.listeningReport) {
                        Label("听歌报告", systemImage: "chart.bar.xaxis")
                    }
                    .pageFormNavigationRow()
                    NavigationLink(value: SettingsPage.localSources) {
                        Label("本地与服务器", systemImage: "externaldrive")
                    }
                    .pageFormNavigationRow()
                    NavigationLink(value: SettingsPage.coverFlow) {
                        Label("Cover Flow", systemImage: "rectangle.stack")
                    }
                    .pageFormNavigationRow()
                    #if os(iOS)
                    LabeledContent {
                        Text(WidgetPublisher.isAvailable ? "可用" : "当前签名下不可用")
                            .foregroundStyle(.secondary)
                    } label: {
                        Label("桌面与锁屏小组件", systemImage: "rectangle.on.rectangle")
                    }
                    Text("长按桌面或锁屏添加「猫乐正在播放」小组件，显示封面与当前歌词。未签名 IPA 经部分签名工具重签后，App Group 可能被替换或移除，小组件会显示占位；巨魔（TrollStore）安装不受影响。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    Text("一键更新：设置 › 关于 › 检查更新。装有巨魔时自动安装新版；否则下载 IPA 后导入签名工具。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    #endif
                    Text("iCloud 播放接力：在下方 iCloud 区开启同步并在各设备选同一个 iCloud Drive 文件夹，即可在设备间接续播放（需登录网易云）。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("猫乐")
                }

                Section("存储空间") {
                    SongCacheControls(automaticLimitMB: automaticCacheLimitMB)

                    NavigationLink(value: SettingsPage.storage) {
                        HStack {
                            Label("存储详情", systemImage: "internaldrive")
                            Spacer()
                            Text(storageModel.snapshot.map { ByteCountFormatter.string(fromByteCount: $0.appBytes, countStyle: .file) } ?? "—")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .pageFormNavigationRow()
                }

                #if os(macOS)
                Section("通用") {
                    NavigationLink(value: Destination.shortcuts) {
                        Label("快捷键", systemImage: "keyboard")
                    }
                    .pageFormNavigationRow()
                }
                #endif

                if account.provider == .netease { SyncSettingsSection() }

                if usesMainColumn {
                    AboutSections(licensesRoute: Destination.openSourceLicenses, showsDisclaimer: $showsDisclaimer)
                } else {
                    AboutSections(licensesRoute: SettingsPage.licenses, showsDisclaimer: $showsDisclaimer)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        // Host presentations on the Form, never on a Section: iOS dismisses them when the List re-renders.
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        .storageSpaceHost(model: storageModel, automaticLimitMB: $automaticCacheLimitMB)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        #if DEBUG
        .sheet(isPresented: $showsOnboardingPreview) {
            // Preview: never changes the accepted disclaimer version or completion state.
            OnboardingView(onDeclineDisclaimer: { showsOnboardingPreview = false },
                           onFinish: { showsOnboardingPreview = false })
        }
        #endif
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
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
                // On iPhone the sheet's openDestination closes settings first.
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

}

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
        // The representable's controller is a child of the sheet's page
        // host; walk up to the presented controller so the whole sheet,
        // navigation bar included, follows the setting. A presented
        // controller has no `parent`, so the walk stops at the sheet host
        // and never reaches the app's main window.
        var controller: UIViewController? = uiViewController.parent ?? uiViewController
        while let current = controller {
            current.overrideUserInterfaceStyle = style
            controller = current.parent
        }
    }
}
#endif
