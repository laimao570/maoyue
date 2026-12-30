import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Pickers and alerts for the custom-source section, hosted on the settings
/// Form (iOS dismisses presentations hosted on a Section when the List re-renders).
/// The one alert this section presents. Several `.alert` modifiers chained
/// on the same view conflict in SwiftUI (only one reliably presents), which
/// swallowed import-failure messages: the file was picked, nothing seemed
/// to happen. Error and delete share this single alert; the link prompt is
/// a sheet instead of a second alert.
enum CustomSourcesAlert: Identifiable {
    case error(String)
    case delete(CustomSource)

    var id: String {
        switch self {
        case .error(let message): return "error:\(message)"
        case .delete(let source): return "delete:\(source.id)"
        }
    }
}

@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var showsFileImporter = false
    @Published var showsLinkPrompt = false
    @Published var link = ""
    @Published var isImporting = false
    @Published var activeAlert: CustomSourcesAlert?

    func showError(_ message: String) { activeAlert = .error(message) }

    #if os(iOS)
    /// The document picker holds its delegate weakly.
    private var pickerDelegate: DocumentPickerDelegate?
    #endif

    /// Opens the file picker.
    ///
    /// iOS deliberately does NOT use SwiftUI's `.fileImporter` here.
    /// On iOS 26+ (the reporter's phone runs iOS 27) SwiftUI's importer
    /// can leave script files unselectable/grayed, and the URLs it
    /// returns are security-scoped references into other apps' file
    /// providers: starting access after the picker dismissed, then
    /// coordinated-reading them, intermittently failed or hung with no
    /// feedback — three rounds of "JS 文件无法导入" on valid scripts.
    /// `UIDocumentPickerViewController` with `asCopy: true` instead has
    /// the system download (iCloud) and copy each picked file into this
    /// app's sandbox before returning, so the bytes are plain local
    /// files with no security scope, no coordinator and no polling.
    /// (Approach learned from Wow-CaiCai/Coda's import implementation;
    /// written independently here.)
    func presentFilePicker() {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        #if os(iOS)
        guard let presenter = Self.topViewController() else {
            let message = String(localized: "无法打开文件选择器，请返回上一页再进入重试")
            CustomSourceStore.shared.recordDiagnostic(
                fileName: String(localized: "从文件导入"), sourceName: nil,
                succeeded: false, message: message)
            showError(message)
            return
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: CustomSourcesPresenter.scriptContentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        let delegate = DocumentPickerDelegate { [weak self] urls in
            guard let self else { return }
            self.pickerDelegate = nil
            // nil = cancelled: no error, no diagnostic noise.
            if let urls { self.importPickedFiles(urls) }
        }
        pickerDelegate = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
        #else
        showsFileImporter = true
        #endif
    }

    #if os(iOS)
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
    #endif

    /// Imports every picked file; one bad file never blocks the rest, and
    /// every file leaves a visible success/failure entry in the import
    /// diagnostics instead of failing silently.
    ///
    /// The bytes are staged synchronously in the picker callback, while
    /// the grant/copy is unquestionably alive. That is safe now: each
    /// file's size is checked first and anything over the script limit
    /// is rejected without being read, so staging is bounded by
    /// 5 MB per file of plain local reads — no iCloud polling, no
    /// coordinated reads, nothing that can stall for seconds.
    func importPickedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            CustomSourceStore.shared.recordDiagnostic(
                fileName: urls.map(\.lastPathComponent).joined(separator: "、"),
                sourceName: nil, succeeded: false,
                message: String(localized: "上一次导入还没完成，这次选择未导入，请稍候重试"))
            return
        }
        let staged: [(fileName: String, data: Data?, failure: String?)] = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return (url.lastPathComponent, nil,
                        String(localized: "是文件夹，请选择里面的 .js 音源文件"))
            }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > CustomSourceStore.maximumScriptSize {
                return (url.lastPathComponent, nil,
                        String(localized: "脚本超过 5 MB（\(size) 字节）"))
            }
            do {
                return (url.lastPathComponent, try Data(contentsOf: url), nil)
            } catch {
                let nsError = error as NSError
                return (url.lastPathComponent, nil,
                        String(localized: "读取失败，请确认文件已下载到本机后重试（\(nsError.domain) \(nsError.code)：\(nsError.localizedDescription)）"))
            }
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            // Let the picker finish dismissing first: an alert or toast
            // presented while it is still on screen is dropped by iOS,
            // which made fast failures look like "nothing happened".
            try? await Task.sleep(for: .milliseconds(500))
            var failures: [String] = []
            var imported: [String] = []
            for file in staged {
                if let failure = file.failure {
                    CustomSourceStore.shared.recordDiagnostic(
                        fileName: file.fileName, sourceName: nil,
                        succeeded: false, message: failure)
                    failures.append("「\(file.fileName)」\(failure)")
                    continue
                }
                guard let data = file.data else { continue }
                do {
                    // Saved = imported. Script loading continues in the
                    // background and its result shows on the row and in
                    // the diagnostics; it must not turn a successful
                    // import into a failure message.
                    let source = try await CustomSourceStore.shared.importScript(data, fileName: file.fileName)
                    imported.append(source.name)
                } catch {
                    // importScript already recorded the diagnostic.
                    failures.append("「\(file.fileName)」\(error.localizedDescription)")
                }
            }
            if !imported.isEmpty {
                ToastCenter.shared.show(imported.count == 1
                    ? String(localized: "已导入「\(imported[0])」")
                    : String(localized: "已导入 \(imported.count) 个音源"))
            }
            if !failures.isEmpty {
                showError(failures.joined(separator: "\n")
                    + "\n" + String(localized: "详情见下方「最近导入诊断」"))
            }
        }
    }

    func importLink(_ address: String) {
        run { try await CustomSourceStore.shared.importOnline(address) }
    }

    func exportToClipboard() {
        do {
            Platform.copyToPasteboard(string: try CustomSourceStore.shared.exportData())
            ToastCenter.shared.show(String(localized: "已复制 \(CustomSourceStore.shared.sources.count) 个音源到剪贴板"))
        } catch {
            showError(error.localizedDescription)
        }
    }

    func importFromClipboard() {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        guard let text = Platform.pasteboardString, !text.isEmpty else {
            showError(String(localized: "剪贴板里没有音源"))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let count = try await CustomSourceStore.shared.importData(text)
                ToastCenter.shared.show(String(localized: "已从剪贴板导入 \(count) 个音源"))
            } catch {
                showError(error.localizedDescription)
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CustomSource) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                ToastCenter.shared.show(String(localized: "已导入「\(source.name)」"))
            } catch {
                showError(error.localizedDescription)
            }
        }
    }
}

#if os(iOS)
/// Bridges `UIDocumentPickerViewController` callbacks (main thread)
/// back to the presentation object. `nil` means the user cancelled.
private final class DocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let onFinish: @MainActor ([URL]?) -> Void

    init(onFinish: @escaping @MainActor ([URL]?) -> Void) {
        self.onFinish = onFinish
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        MainActor.assumeIsolated { onFinish(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        MainActor.assumeIsolated { onFinish(nil) }
    }
}
#endif

/// Settings → 自定义音源 (second-level page; settings home keeps
/// only one entry row): scripts the user imports in the LX Music
/// custom-source format. Meowlody ships none; enabled scripts are
/// tried, top to bottom, before the platform accounts when a
/// track cannot play on its own platform. Presentations are
/// hosted on this page's Form, never on a Section.
struct CustomSourcesView: View {
    @StateObject private var presentation = CustomSourcesPresentation()
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        Form {
            CustomSourcesSection(presentation: presentation)
        }
        .modifier(CustomSourcesPresenter(presentation: presentation))
        #if os(iOS)
        .environment(\.editMode, $editMode)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle(String(localized: "自定义音源"))
    }
}

struct CustomSourcesSection: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject var presentation: CustomSourcesPresentation
    @Environment(\.openURL) private var openURL
    #if os(iOS)
    /// The settings Form's edit mode (a @State binding in SettingsView): while
    /// active, List shows its native reorder grips, as in the play queue.
    @Environment(\.editMode) private var editMode
    private var isReordering: Bool { editMode?.wrappedValue.isEditing == true }
    private func setReordering(_ on: Bool) {
        withAnimation { editMode?.wrappedValue = on ? .active : .inactive }
    }
    #else
    private let isReordering = false
    #endif
    @State private var dragging: String?
    /// Where the current drag began: the row's index and height.
    @State private var dragStart: (index: Int, height: CGFloat)?
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var speedResults: [String: [SourceNodeSpeed]] = [:]
    @State private var speedTesting: Set<String> = []
    @State private var isTestingAll = false
    @State private var allSpeedSummary: String?

    var body: some View {
        Group {
        Section {
            Button { testAllNodes() } label: {
                HStack(spacing: 8) {
                    Label(isTestingAll ? "正在测全部节点…" : "全部节点测速",
                          systemImage: "gauge.with.needle")
                    if isTestingAll { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .modifier(AccountActionStyle())
            .disabled(isTestingAll || !store.sources.contains { $0.isEnabled })
            if let allSpeedSummary {
                Text(allSpeedSummary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Button { sortBySpeed() } label: {
                Label("按测速排序（快到慢）", systemImage: "arrow.up.arrow.down")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .modifier(AccountActionStyle())
            // Sorting is a whole-list decision: only once every enabled
            // source has a result (全部节点测速, or each tested by hand),
            // never after testing just one and sinking the rest untested.
            .disabled(isTestingAll
                      || !store.sources.contains { $0.isEnabled }
                      || store.sources.contains { $0.isEnabled && speedResults[$0.id] == nil && $0.speedTestedAt == nil })
            ForEach(store.sources) { source in
                row(source)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: SourceRowFrames.self,
                                                   value: [source.id: proxy.frame(in: .global)])
                        }
                    }
            }
            #if os(iOS)
            .onMove { store.move(fromOffsets: $0, toOffset: $1) }
            #endif
            .onDelete { offsets in
                offsets.map { store.sources[$0] }.forEach { store.remove($0.id) }
            }

            Button { presentation.presentFilePicker() } label: {
                actionLabel("从文件导入", systemImage: "doc.badge.plus")
            }
            .modifier(AccountActionStyle())
            Button {
                presentation.link = ""
                presentation.showsLinkPrompt = true
            } label: {
                actionLabel("从链接导入", systemImage: "link.badge.plus")
            }
            .modifier(AccountActionStyle())
            Button { presentation.exportToClipboard() } label: {
                actionLabel("导出音源到剪贴板", systemImage: "square.and.arrow.up")
            }
            .modifier(AccountActionStyle())
            .disabled(store.sources.isEmpty)
            Button { presentation.importFromClipboard() } label: {
                actionLabel("从剪贴板导入音源", systemImage: "square.and.arrow.down")
            }
            .modifier(AccountActionStyle())
            if presentation.isImporting { ProgressView("正在导入音源…") }
        } header: {
            HStack {
                Text("自定义音源")
                #if os(iOS)
                Spacer()
                if store.sources.count > 1 || isReordering {
                    Button(isReordering ? "完成" : "排序") { setReordering(!isReordering) }
                    .font(Theme.Typography.caption.weight(.semibold))
                    .textCase(nil)
                }
                #endif
            }
        } footer: {
            Text("Meowlody 不提供、也不推荐任何音源，导入的脚本及其访问的服务由你自行选择并承担责任，请遵守所在地法律法规。")
        }
        .disabled(presentation.isImporting)
        .onPreferenceChange(SourceRowFrames.self) { rowFrames = $0 }
        .task { await store.loadEnabled() }
        #if os(iOS)
        .onChange(of: store.sources.count) { count in
            if count < 2 { setReordering(false) }
        }
        #endif

        diagnosticsSection
        }
    }

    /// 最近导入诊断：every picked file, link and clipboard import leaves
    /// a per-file success/failure entry with the reason (persisted, so
    /// it survives relaunch). This is the first place to look when an
    /// import seems to do nothing.
    @ViewBuilder
    private var diagnosticsSection: some View {
        Section {
            if store.importDiagnostics.isEmpty {
                Text("还没有导入记录。点「从文件导入」选择 .js 音源文件后，这里会逐个显示每个文件的导入结果和失败原因。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.importDiagnostics.prefix(12)) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: entry.succeeded
                              ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(entry.succeeded ? Color.green : Color.red)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.fileName)
                                    .font(Theme.Typography.caption.weight(.semibold))
                                    .lineLimit(1)
                                Text(entry.date, format: .dateTime.month().day().hour().minute())
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.message)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(entry.succeeded ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                        }
                    }
                }
                Button(role: .destructive) { store.clearImportDiagnostics() } label: {
                    actionLabel("清除导入诊断", systemImage: "trash")
                }
                .modifier(AccountActionStyle())
            }
        } header: {
            Text("最近导入诊断")
        } footer: {
            Text("只记录文件名、音源名和成功/失败原因，不记录脚本内容。导入后加载失败的音源已保存，可在上方长按「重新加载」。")
        }
    }

    /// One tap tests every enabled source's nodes concurrently;
    /// per-row results land in the same rows as the single-source
    /// test, plus one summary line. No per-source tapping needed.
    private func testAllNodes() {
        let enabled = store.sources.filter { $0.isEnabled }
        guard !enabled.isEmpty, !isTestingAll else { return }
        isTestingAll = true
        allSpeedSummary = nil
        speedTesting.formUnion(enabled.map { $0.id })
        Task {
            var reachable = 0
            var total = 0
            var fastest: (name: String, ms: Int)?
            await withTaskGroup(of: (CustomSource, [SourceNodeSpeed]).self) { group in
                for source in enabled {
                    group.addTask { (source, await SourceSpeedTester.test(script: source.script)) }
                }
                for await (source, results) in group {
                    speedResults[source.id] = results
                    if !results.isEmpty {
                        store.recordSpeed(id: source.id,
                                          milliseconds: results.compactMap { $0.milliseconds }.min())
                    }
                    speedTesting.remove(source.id)
                    total += results.count
                    reachable += results.filter { $0.milliseconds != nil }.count
                    if let best = results.compactMap({ $0.milliseconds }).min(),
                       fastest == nil || best < fastest!.ms {
                        fastest = (source.name, best)
                    }
                }
            }
            isTestingAll = false
            if total == 0 {
                allSpeedSummary = String(localized: "已启用音源里没有可测速的节点地址")
            } else if let fastest {
                allSpeedSummary = String(localized: "测完 \(enabled.count) 个音源：\(reachable)/\(total) 个节点可达，最快「\(fastest.name)」\(fastest.ms) ms")
            } else {
                allSpeedSummary = String(localized: "测完 \(enabled.count) 个音源：\(total) 个节点全部不可达")
            }
        }
    }

    /// One tap after a speed test: enabled sources reorder by
    /// their fastest node, quick to slow; unreachable sources sink
    /// below reachable ones, untested/disabled keep their relative
    /// order at the end. The new order persists in the store and
    /// is the order playback tries sources in.
    private func sortBySpeed() {
        // Reachable (fastest first) < untested < tested-but-unreachable.
        func rank(_ source: CustomSource) -> (Int, Int) {
            if let results = speedResults[source.id] {
                guard let best = results.compactMap({ $0.milliseconds }).min() else { return (2, 0) }
                return (0, best)
            }
            if let ms = source.speedMilliseconds { return (0, ms) }
            return source.speedTestedAt == nil ? (1, 0) : (2, 0)
        }
        let enabled = store.sources.filter { $0.isEnabled }
        let ranked = enabled.enumerated().sorted { lhs, rhs in
            let left = rank(lhs.element), right = rank(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map { $0.element.id }
        let rest = store.sources.filter { !$0.isEnabled }.map { $0.id }
        withAnimation { store.reorder(ids: ranked + rest) }
        ToastCenter.shared.show(String(localized: "已按测速排序，播放时按此顺序选源"))
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func row(_ source: CustomSource) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(get: { source.isEnabled }, set: { store.setEnabled(source.id, $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            availabilityDot(source)
                            Text(source.name)
                        }
                        if let detail = Self.detail(source) {
                            Text(detail)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        status(source)
                        speedRow(source)
                    }
                }
                if let notice = store.updateNotices[source.id] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.log)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(3)
                        if let url = notice.url {
                            Button("查看更新") { openURL(url) }
                                .font(Theme.Typography.caption)
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
            #if os(macOS)
            if store.sources.count > 1 {
                dragHandle(source)
            }
            #endif
        }
        .contextMenu(isReordering ? nil : ContextMenu {
            Button {
                Task { await store.reload(source.id) }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            if let address = source.sourceURL {
                Button {
                    presentation.importLink(address)
                } label: {
                    Label("重新下载", systemImage: "arrow.down.circle")
                }
            }
            if let index = store.sources.firstIndex(of: source) {
                if index > 0 {
                    Button {
                        store.move(fromOffsets: [index], toOffset: index - 1)
                    } label: {
                        Label("上移", systemImage: "arrow.up")
                    }
                }
                if index < store.sources.count - 1 {
                    Button {
                        store.move(fromOffsets: [index], toOffset: index + 2)
                    } label: {
                        Label("下移", systemImage: "arrow.down")
                    }
                }
            }
            Divider()
            Button(role: .destructive) {
                presentation.activeAlert = .delete(source)
            } label: {
                Label("删除", systemImage: "trash")
            }
        })
    }

    #if os(macOS)
    /// The ≡ grip, like the play queue's: drag it up or down and the row
    /// trades places with each row the pointer passes.
    private func dragHandle(_ source: CustomSource) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(dragging == source.id ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
            .frame(width: 28, height: 36)
            .contentShape(Rectangle())
            #if os(macOS)
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            #endif
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in reorder(source.id, by: value.translation.height) }
                    .onEnded { _ in
                        dragging = nil
                        dragStart = nil
                    }
            )
            .accessibilityLabel("拖动以调整「\(source.name)」的顺序")
    }

    /// Moves the row one place per row height dragged, counted from where
    /// the drag began, so it does not depend on other rows' frames updating.
    private func reorder(_ id: String, by translation: CGFloat) {
        guard let current = store.sources.firstIndex(where: { $0.id == id }) else { return }
        if dragging != id || dragStart == nil {
            dragging = id
            dragStart = (current, max(rowFrames[id]?.height ?? 60, 30))
        }
        guard let start = dragStart else { return }
        let target = min(max(start.index + Int((translation / start.height).rounded()), 0), store.sources.count - 1)
        guard target != current else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            store.move(fromOffsets: [current], toOffset: target > current ? target + 1 : target)
        }
    }
    #endif

    /// 音源节点测速：真实请求脚本引用的节点并计时，结果按延迟排序。
    @ViewBuilder
    private func speedRow(_ source: CustomSource) -> some View {
        HStack(spacing: 8) {
            Button {
                speedTesting.insert(source.id)
                Task {
                    let results = await SourceSpeedTester.test(script: source.script)
                    speedResults[source.id] = results
                    if !results.isEmpty {
                        store.recordSpeed(id: source.id,
                                          milliseconds: results.compactMap { $0.milliseconds }.min())
                    }
                    speedTesting.remove(source.id)
                }
            } label: {
                Label(speedTesting.contains(source.id) ? "测速中…" : "节点测速",
                      systemImage: "gauge.with.needle")
                    .font(Theme.Typography.caption)
            }
            .buttonStyle(.borderless)
            .disabled(speedTesting.contains(source.id))
            if speedTesting.contains(source.id) {
                ProgressView().controlSize(.small)
            }
        }
        if let results = speedResults[source.id] {
            if results.isEmpty {
                Text("脚本里没有可测速的节点地址")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(results) { node in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(node.milliseconds == nil ? Color.red
                                  : (node.milliseconds! < 300 ? Color.green : Color.orange))
                            .frame(width: 7, height: 7)
                        Text(node.host)
                            .font(Theme.Typography.caption)
                            .lineLimit(1)
                        Spacer()
                        Text(node.label)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    /// Green when the script loaded and declared platforms, red when it failed,
    /// gray (breathing while loading) when it is off or not loaded yet.
    private func availabilityDot(_ source: CustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let (color, label): (Color, String) = {
            guard source.isEnabled else { return (.gray, String(localized: "已停用")) }
            switch status {
            case .ready: return (.green, String(localized: "可用"))
            case .failed: return (.red, String(localized: "不可用"))
            case .loading: return (.gray, String(localized: "加载中…"))
            case .idle: return (.gray, String(localized: "未加载"))
            }
        }()
        return StatusDot(color: color, isChecking: source.isEnabled && status == .loading, help: label,
                         accessibilityLabel: String(localized: "音源状态：\(label)"))
    }

    @ViewBuilder
    private func status(_ source: CustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// "v1.2 · 作者"; versions already spelled with a leading v keep it once.
    static func detail(_ source: CustomSource) -> String? {
        let version = source.version.trimmingCharacters(in: .whitespaces)
        let versionText = version.isEmpty ? nil
            : (version.first.map { $0 == "v" || $0 == "V" } == true ? version : "v\(version)")
        let parts = [versionText, source.author.isEmpty ? nil : source.author].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = ["wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我", "mg": "咪咕", "qs": "汽水"]

    /// "网易云、QQ 音乐 · 最高 flac".
    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let order = ["wy", "tx", "kg", "kw", "mg", "qs"]
        let names = order.filter { capabilities[$0] != nil }.compactMap { platformNames[$0] }
        let best = CustomUnblockSource.tokenOrder.last { token in capabilities.values.contains { $0.contains(token) } }
        return names.joined(separator: "、") + (best.map { " · 最高 \($0)" } ?? "")
    }
}

private struct SourceRowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct CustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CustomSourcesPresentation

    /// LX scripts arrive as `.js`, but chat apps and browsers often rename
    /// them (`.js.txt`, no extension, dynamic UTIs that show grayed out).
    /// Accept every text/data flavour plus the script extensions explicitly
    /// so the picker never grays a real script out; content is validated
    /// after reading, with a clear message when it is not a script.
    static let scriptContentTypes: [UTType] = {
        var types: [UTType] = [.javaScript, .sourceCode, .plainText, .text, .json, .data, .item]
        for ext in ["js", "mjs", "cjs", "txt"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            // iOS presents UIDocumentPickerViewController directly (see
            // presentFilePicker); SwiftUI's fileImporter is macOS-only here.
            .fileImporter(isPresented: $presentation.showsFileImporter,
                          allowedContentTypes: Self.scriptContentTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    presentation.importPickedFiles(urls)
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        CustomSourceStore.shared.recordDiagnostic(
                            fileName: String(localized: "从文件导入"), sourceName: nil,
                            succeeded: false, message: error.localizedDescription)
                        presentation.showError(error.localizedDescription)
                    }
                }
            }
            #endif
            .sheet(isPresented: $presentation.showsLinkPrompt) {
                CustomSourceLinkPrompt(presentation: presentation)
            }
            .alert(item: $presentation.activeAlert) { alert in
                switch alert {
                case .error(let message):
                    Alert(title: Text("导入失败"), message: Text(message),
                          dismissButton: .default(Text("好")))
                case .delete(let source):
                    Alert(title: Text("删除音源？"),
                          message: Text("将删除「\(source.name)」，之后需要重新导入才能使用。"),
                          primaryButton: .destructive(Text("删除")) { CustomSourceStore.shared.remove(source.id) },
                          secondaryButton: .cancel(Text("取消")))
                }
            }
    }
}


/// Link import as a small sheet, so the section needs only one alert.
private struct CustomSourceLinkPrompt: View {
    @ObservedObject var presentation: CustomSourcesPresentation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("从链接导入").font(.headline)
            Text("输入音源脚本的下载地址")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("https://", text: $presentation.link)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("导入") {
                    presentation.importLink(presentation.link)
                    dismiss()
                }
                .compatGlassButtonStyle(prominent: true)
                .disabled(presentation.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        #if os(iOS)
        .presentationDetents([.height(220)])
        #else
        .frame(minWidth: 380)
        #endif
    }
}
