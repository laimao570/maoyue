import SwiftUI

/// Product information, updates, project links and notices, shown inline in
/// Settings. `licensesRoute` is pushed on the hosting stack, which differs per
/// platform; the disclaimer sheet is hosted on the Form by the caller.
///
/// Layout: a brand banner and a feature-highlight grid sit in their own
/// sections as clear-background card rows, then plain grouped sections carry
/// the version facts, update controls, links and legal entries. Every fact
/// and action from the original single-section layout is kept.
struct AboutSections<LicensesRoute: Hashable>: View {
    let licensesRoute: LicensesRoute
    @Binding var showsDisclaimer: Bool
    private let info = AppAboutInfo()

    var body: some View {
        Section {
            AboutHeader(info: info)
                .aboutCardRow()
        } header: {
            Text("关于")
        }

        Section {
            AboutFeatureGrid()
                .aboutCardRow()
        } header: {
            Text("功能亮点")
        }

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
        } header: {
            Text("版本信息")
        }

        Section {
            AboutUpdateRows()
        } header: {
            Text("更新")
        }

        Section {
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
        } header: {
            Text("链接与反馈")
        }

        Section {
            NavigationLink(value: licensesRoute) {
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
        } header: {
            Text("许可与声明")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("猫乐 以 GNU AGPL v3.0 开源，使用并参考了多个开源项目。")
                Text("基于 Heartbeat 二次开发，感谢原作者。")
                Text("致谢：Heartbeat、Moumusic、Coda、Kumone、Neiro、Aloha、Lyrimuse、Musify、Spotube、MeloX、MeiloX、Zoomable、Reorderable、AMLL（amll-ttml-db）、梅、NeriPlayer、BeatNet（Mojtaba Heydari，CC BY 4.0）等开源项目，猫乐借鉴其思路并二次开发，许可证见「开源许可与致谢」。")
                Text("猫乐 是非官方的第三方客户端，与各音乐平台无关。音乐内容与数据均来自当前选择的音乐平台，版权归原权利人所有。")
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

/// Two-column highlight cards. Copy stays with features the app actually
/// ships (see AGENTS.md); nothing here is a data source.
private struct AboutFeatureGrid: View {
    private struct Feature: Identifiable {
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
        let systemImage: String
        let tint: Color
        var id: String { systemImage }
    }

    private let features: [Feature] = [
        Feature(title: "官方动态封面", detail: "Apple · 网易云 · QQ 官方动态",
                systemImage: "photo.stack", tint: Theme.accent),
        Feature(title: "锁屏封面歌词", detail: "锁屏动态封面与歌词列浮层",
                systemImage: "lock.fill", tint: .indigo),
        Feature(title: "五平台聚合", detail: "网易云 · QQ · 酷狗 · 汽水 · 波点",
                systemImage: "square.stack.3d.up.fill", tint: .teal),
        Feature(title: "逐字歌词与翻译", detail: "逐字高亮，译文跟随原文",
                systemImage: "text.bubble.fill", tint: .purple),
        Feature(title: "官方 MV 播放", detail: "播放页完整播放官方 MV",
                systemImage: "play.rectangle.fill", tint: .orange),
        Feature(title: "流光背景", detail: "封面取色的沉浸播放氛围",
                systemImage: "sparkles", tint: .pink),
    ]

    var body: some View {
        Grid(horizontalSpacing: Theme.Spacing.control, verticalSpacing: Theme.Spacing.control) {
            ForEach(Array(stride(from: 0, to: features.count, by: 2)), id: \.self) { index in
                GridRow {
                    featureCard(features[index])
                    if index + 1 < features.count {
                        featureCard(features[index + 1])
                    } else {
                        Color.clear
                    }
                }
            }
        }
        // Room inside the row so the card shadows are not clipped.
        .padding(.vertical, 6)
    }

    private func featureCard(_ feature: Feature) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            AboutIconBadge(systemImage: feature.systemImage, tint: feature.tint, size: 36)
            Text(feature.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            Text(feature.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .aboutGlassCard()
        .accessibilityElement(children: .combine)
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

/// 猫乐's own licenses plus the acknowledgement index from ThirdPartyNotices.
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
                    documentRow(.license, title: "猫乐", license: "GNU AGPL v3.0",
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
