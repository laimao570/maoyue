import SwiftUI

/// Product information, updates, project links and notices, shown inline in
/// Settings. `licensesRoute` is pushed on the hosting stack, which differs per
/// platform; the disclaimer sheet is hosted on the Form by the caller.
///
/// Layout (洋洋视频形态): brand header on top (icon + Meowlody + subtitle),
/// then ONE card of list rows (icon + name + right value/arrow), no group
/// headers at all, no feature-highlight grid. Content is Meowlody's own:
/// version/build/developer, update, repository links, thanks, licenses
/// and disclaimer.
struct AboutSections<LicensesRoute: Hashable>: View {
    let licensesRoute: LicensesRoute
    @Binding var showsDisclaimer: Bool
    private let info = AppAboutInfo()
    @State private var showsWhatsNew = false

    var body: some View {
        Section {
            AboutHeader(info: info)
                .aboutCardRow()
        }

        // Single card, no group headers.
        Section {
            Group {
                LabeledContent {
                    Text(info.version)
                        .foregroundStyle(.secondary)
                } label: {
                    AboutRowLabel(title: "版本", systemImage: "number", tint: Theme.accent)
                }
                LabeledContent {
                    Text(info.build)
                        .foregroundStyle(.secondary)
                } label: {
                    AboutRowLabel(title: "构建号", systemImage: "hammer", tint: .indigo)
                }
                if let commit = info.commit {
                    LabeledContent {
                        Text(commit)
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } label: {
                        AboutRowLabel(title: "提交", systemImage: "arrow.triangle.branch", tint: .teal)
                    }
                }
                LabeledContent {
                    Text(info.developer)
                        .foregroundStyle(.secondary)
                } label: {
                    AboutRowLabel(title: "开发者", systemImage: "person", tint: .purple)
                }
            }
            .textSelection(.enabled)
            AboutUpdateRows()
            if let whatsNewEntry = WhatsNew.current {
            Button {
                showsWhatsNew = true
            } label: {
                HStack(spacing: Theme.Spacing.control) {
                    AboutIconBadge(systemImage: "megaphone.fill", tint: .pink)
                    Text("本版更新内容")
                    Spacer(minLength: 8)
                    // The entry's own version: when this build is newer
                    // than the newest bundled entry, the notes shown are
                    // that entry's, not this build's.
                    Text(whatsNewEntry.version)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showsWhatsNew) {
                if let entry = WhatsNew.current {
                    WhatsNewView(entry: entry)
                }
            }
            }
            if let url = info.websiteURL {
                AboutLinkRow(title: "官网", systemImage: "globe", tint: Theme.accent,
                             detail: AppAboutInfo.displayAddress(url), url: url)
            }
            if let url = info.repositoryURL {
                AboutLinkRow(title: "GitHub 仓库", systemImage: "chevron.left.forwardslash.chevron.right",
                             tint: Color(red: 0.16, green: 0.17, blue: 0.20),
                             detail: info.repository, url: url)
            }
            if let url = info.issuesURL {
                AboutLinkRow(title: "问题反馈", systemImage: "exclamationmark.bubble", tint: .orange,
                             detail: nil, url: url)
            }
            if let url = info.releasesURL {
                AboutLinkRow(title: "版本发布", systemImage: "shippingbox", tint: .teal,
                             detail: nil, url: url)
            }
            // 直达链接：手机底栏路径类型 [Destination] 推不进
            // SettingsPage 值（点按只高亮不跳转），直达两种栈都能推。
            NavigationLink {
                OpenSourceLicensesView()
            } label: {
                AboutRowLabel(title: "开源许可与致谢", systemImage: "doc.text", tint: Theme.accent)
            }
            .pageFormNavigationRow()

            Button {
                showsDisclaimer = true
            } label: {
                AboutRowLabel(title: "查看完整免责声明", systemImage: "exclamationmark.shield", tint: .orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("Meowlody 以 GNU AGPL v3.0 开源，使用并参考了多个开源项目。")
                Text("基于 Heartbeat 二次开发，保留其部分功能，感谢原作者。")
                Text("当前功能：五平台聚合、我的歌单二级菜单按账号分类与全部歌单总和、官方动态封面与锁屏小封面、七种进度条跟手拖动、设置搜索。")
                Text("致谢借鉴：Coda、kumone、MeloX、AudioStreaming、Beans-Music、apple-like-waves（胶囊频谱）、Miulu（跨平台自建歌单）等开源项目，许可证见「开源许可与致谢」。")
                Text("Meowlody 是非官方的第三方客户端，与各音乐平台无关。音乐内容与数据均来自当前选择的音乐平台，版权归原权利人所有。")
            }
        }
    }
}

private extension View {
    /// A card row inside the grouped Form: the row's own grouped fill and
    /// separator go away and the content stretches to the section card's
    /// edges, so the card itself provides the surface. Vertical breathing
    /// room lives inside the card views so their shadows are not clipped
    /// by the row bounds. On macOS the custom grouped form ignores the
    /// list-row modifiers and the card simply nests in the section surface.
    func aboutCardRow() -> some View {
        listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
    }

    /// Liquid-glass card surface: native `glassEffect` on OS 26 and an
    /// ultra-thin material with edge highlights below that (both via
    /// `compatGlass`), plus a faint brand tint, a hairline stroke and a
    /// soft shadow. Follows the system color scheme throughout.
    func aboutGlassCard(cornerRadius: CGFloat = Theme.Radius.panel) -> some View {
        modifier(AboutGlassCard(cornerRadius: cornerRadius))
    }
}

private struct AboutGlassCard: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                shape.fill(Theme.accent.opacity(colorScheme == .dark ? 0.10 : 0.05))
                    .allowsHitTesting(false)
            }
            .compatGlass(in: shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(colorScheme == .dark ? 0.28 : 0.65),
                                 Theme.accent.opacity(colorScheme == .dark ? 0.30 : 0.18)],
                        startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: 10, y: 4)
    }
}

/// Small gradient icon badge that leads the plain grouped rows, so the
/// sections below the banner share the brand's visual language.
private struct AboutIconBadge: View {
    let systemImage: String
    let tint: Color
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [tint, tint.opacity(0.72)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .shadow(color: tint.opacity(0.35), radius: 4, y: 2)
            .accessibilityHidden(true)
    }
}

private struct AboutRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            AboutIconBadge(systemImage: systemImage, tint: tint)
            Text(title)
        }
    }
}

private struct AboutUpdateRows: View {
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @ObservedObject private var updater = UpdaterManager.shared
    #endif
    #if os(iOS)
    @ObservedObject private var iosUpdater = IOSUpdater.shared

    /// Last check result, shown on the row itself so 关于 answers
    /// "am I current?" without opening the sheet. A failed automatic
    /// check only lands here as text — it never pops anything.
    private var updateStatus: String? {
        switch iosUpdater.phase {
        case .idle: return nil
        case .checking: return "正在检查…"
        case .upToDate: return "已是最新版本"
        case .available(let release):
            return iosUpdater.ignoredVersion == release.version
                ? "新版本 \(release.version)（已忽略）"
                : "新版本 \(release.version)"
        case .downloading(let progress): return "正在下载 \(Int(progress * 100))%"
        case .readyToInstall: return "下载完成"
        case .handedOff: return "已移交 TrollStore"
        case .failed: return "检查失败，点按重试"
        }
    }
    #endif

    var body: some View {
        Toggle(isOn: $settings.autoCheckUpdates) {
            AboutRowLabel(title: "启动时自动检查更新", systemImage: "clock.arrow.circlepath", tint: .teal)
        }
        .tint(Theme.accent)
        Button {
            #if os(iOS)
            IOSUpdater.shared.check(interactive: true)
            #else
            updater.checkForUpdates()
            #endif
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                AboutIconBadge(systemImage: "arrow.triangle.2.circlepath", tint: Theme.accent)
                Text("检查更新")
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.accent)
                Spacer(minLength: 8)
                #if os(iOS)
                if let updateStatus {
                    Text(updateStatus)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                #endif
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .disabled(!updater.canCheckForUpdates)
        #endif
        .task {
            // Entering 关于 also checks (throttled inside IOSUpdater),
            // unless the user turned automatic checks off.
            #if os(iOS)
            if settings.autoCheckUpdates {
                IOSUpdater.shared.check(interactive: false)
            }
            #endif
        }
    }
}

/// Brand banner: the cat-series blue gradient, the app icon, the name and a
/// version capsule, with faint oversized notes clipped into the backdrop.
private struct AboutHeader: View {
    let info: AppAboutInfo

    var body: some View {
        HStack(spacing: Theme.Spacing.component) {
            AppIconImage()
                .frame(width: 76, height: 76)
                .overlay {
                    #if os(iOS)
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                    #else
                    Color.clear
                    #endif
                }
                .shadow(color: .black.opacity(0.28), radius: 10, y: 5)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(info.name)
                    .font(.title.bold())
                    .foregroundStyle(.white)
                Text("多平台音乐客户端")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                versionCapsule
                    .padding(.top, 3)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { backdrop }
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.28), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: Theme.accent.opacity(0.38), radius: 16, y: 8)
        // Room inside the row so the banner shadow is not clipped.
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var versionCapsule: some View {
        Text(verbatim: "版本 \(info.version) · 构建 \(info.build)")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.white.opacity(0.20), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(.white.opacity(0.38), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }

    private var backdrop: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.243, green: 0.561, blue: 0.949), Theme.accent, Theme.accentDeep],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            // Soft light pools and oversized notes, clipped to the banner.
            Circle()
                .fill(.white.opacity(0.16))
                .frame(width: 190, height: 190)
                .offset(x: 150, y: -95)
            Circle()
                .fill(.white.opacity(0.10))
                .frame(width: 130, height: 130)
                .offset(x: -170, y: 85)
            Image(systemName: "music.quarternote.3")
                .font(.system(size: 92, weight: .semibold))
                .foregroundStyle(.white.opacity(0.16))
                .rotationEffect(.degrees(14))
                .offset(x: 128, y: 26)
            Image(systemName: "music.note")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white.opacity(0.14))
                .rotationEffect(.degrees(-12))
                .offset(x: 66, y: -42)
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct AppIconImage: View {
    var body: some View {
        #if os(macOS)
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
        #else
        if let icon = Self.primaryIcon {
            Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
        }
        #endif
    }

    #if os(iOS)
    private static let primaryIcon: UIImage? = {
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = Bundle.main.object(forInfoDictionaryKey: key) as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
                  let name = (primary["CFBundleIconFiles"] as? [String])?.last,
                  let image = UIImage(named: name) else { continue }
            return image
        }
        return nil
    }()
    #endif
}

private struct AboutLinkRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    let tint: Color
    let detail: String?
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: Theme.Spacing.control) {
                AboutRowLabel(title: title, systemImage: systemImage, tint: tint)
                Spacer(minLength: 8)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(url.absoluteString))
    }
}

/// Meowlody's own licenses plus the acknowledgement index from ThirdPartyNotices.
/// Entries come only from parsing that document, so the list never drifts
/// from the maintained index and nothing is hardcoded here.
struct OpenSourceLicensesView: View {
    private let info = AppAboutInfo()
    private let groups = BundledLegalDocument.thirdPartyNotices.text.map(ThirdPartyNotices.parse) ?? []
    @State private var document: BundledLegalDocument?
    @Environment(\.openURL) private var openURL

    private var entryCount: Int {
        groups.reduce(0) { $0 + $1.entries.count }
    }

    var body: some View {
        Form {
            Group {
                Section {
                    summaryCard
                        .aboutCardRow()
                }

                Section {
                    documentRow(.license, title: "Meowlody", license: "GNU AGPL v3.0",
                                systemImage: "music.note", tint: Theme.accent)
                    documentRow(.copying, title: "GNU GPL v3.0", license: "LGPL 引用的通用条款",
                                systemImage: "doc.text.fill", tint: .indigo)
                    documentRow(.thirdPartyNotices, title: "第三方声明", license: "完整的引用说明与修改记录",
                                systemImage: "list.bullet.rectangle.fill", tint: .teal)
                } header: {
                    Text("许可证")
                }

                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                    Section {
                        ForEach(Array(group.entries.enumerated()), id: \.offset) { _, entry in
                            ProjectRow(entry: entry)
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(verbatim: group.title)
                            Spacer(minLength: 8)
                            Text(verbatim: "\(group.entries.count) 项")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .textCase(nil)
                    }
                }

                if groups.isEmpty, let url = info.fileURL("ThirdPartyNotices/README.md") {
                    Section("致谢") {
                        AboutLinkRow(title: "在 GitHub 查看第三方声明", systemImage: "doc.text.magnifyingglass",
                                     tint: Theme.accent, detail: nil, url: url)
                    }
                }

                Section {
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(.pink)
                            .accessibilityHidden(true)
                        Text("感谢以上开源项目及其作者。各项目的许可证以其仓库中的文本为准。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        .navigationTitle("开源许可与致谢")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $document) { LegalDocumentSheet(document: $0) }
    }

    /// Counts are read from the parsed notices, never written by hand.
    private var summaryCard: some View {
        HStack(spacing: Theme.Spacing.component) {
            AboutIconBadge(systemImage: "heart.fill", tint: .pink, size: 46)
            VStack(alignment: .leading, spacing: 4) {
                Text("感谢开源社区")
                    .font(.headline)
                if groups.isEmpty {
                    Text("第三方声明见下方链接，许可证以各项目仓库文本为准。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: "共 \(entryCount) 个借鉴项目，分为 \(groups.count) 组，许可证逐项列出。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .aboutGlassCard()
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func documentRow(_ doc: BundledLegalDocument, title: LocalizedStringKey,
                             license: LocalizedStringKey, systemImage: String,
                             tint: Color) -> some View {
        Button {
            if doc.bundleURL != nil {
                document = doc
            } else if let url = info.fileURL(doc.rawValue) {
                openURL(url)
            }
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                AboutIconBadge(systemImage: systemImage, tint: tint, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .fontWeight(.medium)
                    Text(license)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ProjectRow: View {
    let entry: ThirdPartyNoticeEntry
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let url = entry.url {
            Link(destination: url) { content(showsArrow: true) }
                .buttonStyle(.plain)
        } else {
            content(showsArrow: false)
        }
    }

    private func content(showsArrow: Bool) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            initialBadge
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.name)
                    .fontWeight(.medium)
                    .lineLimit(2)
                if let license = entry.license {
                    Text(LocalizedStringKey(license))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(colorScheme == .dark ? 0.20 : 0.11),
                                    in: Capsule())
                }
            }
            Spacer(minLength: 8)
            if showsArrow {
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    /// First character of the project name in a tinted tile; the name itself
    /// still comes from the parsed notices.
    private var initialBadge: some View {
        Text(verbatim: String(entry.name.prefix(1)).uppercased())
            .font(.subheadline.weight(.bold))
            .foregroundStyle(Theme.accent)
            .frame(width: 36, height: 36)
            .background(Theme.accent.opacity(colorScheme == .dark ? 0.18 : 0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(colorScheme == .dark ? 0.35 : 0.20),
                                  lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }
}

private struct LegalDocumentSheet: View {
    let document: BundledLegalDocument
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(verbatim: document.text ?? "")
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle(Text(verbatim: document.rawValue))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}
