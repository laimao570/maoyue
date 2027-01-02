#if os(iOS)
import SwiftUI
import UIKit

/// iOS in-app updater, Dopamine-style. Detects a newer GitHub release,
/// downloads the IPA with a circular progress ring, then hands it to
/// TrollStore for installation via `apple-magnifier://install?url=`.
///
/// Auto-install requires **TrollStore** (which registers the
/// `apple-magnifier` scheme and installs unsigned IPAs system-wide). On a
/// plain AltStore/SideStore sideload there is no such install primitive, so
/// the updater falls back to opening the release page for a manual reinstall.
@MainActor
final class IOSUpdater: NSObject, ObservableObject {
    static let shared = IOSUpdater()

    enum Phase {
        case idle
        case checking
        case upToDate
        case available(ReleaseChecker.Release)
        case downloading(Double)        // 0…1
        case readyToInstall(URL)        // local .ipa (non-TrollStore)
        case handedOff                  // passed to TrollStore
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var showSheet = false
    /// Only the latest check may publish its result: a slow earlier
    /// check used to overwrite a newer check's answer (or reopen the
    /// sheet after the user had already dealt with it).
    private var checkGeneration = 0
    /// Automatic checks are throttled: launch and entering 关于 both ask,
    /// but GitHub's unauthenticated API budget is 60/hour/IP, so repeat
    /// automatic checks inside half an hour are skipped. A manual tap on
    /// 「检查更新」 always checks.
    private var lastCheckAt: Date?
    private static let ignoredVersionKey = "updater.ignoredVersion"

    /// The version the user chose to skip with 「忽略此版本」. It only
    /// suppresses the automatic popup for that exact version: a manual
    /// check still shows it, and the next newer version pops again.
    var ignoredVersion: String? {
        UserDefaults.standard.string(forKey: Self.ignoredVersionKey)
    }

    func ignore(_ release: ReleaseChecker.Release) {
        UserDefaults.standard.set(release.version, forKey: Self.ignoredVersionKey)
        showSheet = false
    }

    /// The one in-flight download, if any. Continuation, task and session
    /// live together so a second download can never overwrite the first
    /// one's continuation (leaving it unresumed forever) or filename.
    private var activeDownload: (continuation: CheckedContinuation<URL, Error>,
                                 task: URLSessionDownloadTask,
                                 session: URLSession)?

    func check(interactive: Bool) {
        // Keep a network update sheet from stealing input during transition UI tests.
        if !interactive && ProcessInfo.processInfo.environment["CODA_PLAYER_TRANSITION_DIAGNOSTICS"] == "1" { return }
        // A check must not clobber an in-flight download's phase.
        if case .downloading = phase {
            if interactive { showSheet = true }
            return
        }
        if !interactive, let lastCheckAt,
           Date().timeIntervalSince(lastCheckAt) < 30 * 60 {
            return
        }
        lastCheckAt = Date()
        phase = .checking
        if interactive { showSheet = true }
        checkGeneration += 1
        let generation = checkGeneration
        Task {
            do {
                let latest = try await ReleaseChecker.latest()
                guard generation == checkGeneration else { return }
                if case .downloading = phase { return }
                if ReleaseChecker.isNewer(latest.version, than: ReleaseChecker.currentVersion) {
                    phase = .available(latest)
                    // An ignored version never pops on its own again;
                    // it stays visible in 关于 and on a manual check.
                    showSheet = interactive || ignoredVersion != latest.version
                } else {
                    phase = .upToDate
                    if !interactive { showSheet = false }
                }
            } catch {
                guard generation == checkGeneration else { return }
                if case .downloading = phase { return }
                phase = .failed(error.localizedDescription)
                // A background check that fails must not pop the sheet.
                if !interactive { showSheet = false }
            }
        }
    }

    /// TrollStore path (Dopamine-style): hand the remote IPA URL straight to
    /// TrollStore via its `apple-magnifier://install` scheme. We do **not**
    /// detect TrollStore first — detection via `canOpenURL` /
    /// `LSApplicationProxy` is unreliable and produced false negatives (present
    /// but reported "not detected"). `UIApplication.open` does not require the
    /// scheme to be whitelisted, so we always fire it: if TrollStore is
    /// installed it fetches and installs the IPA with its own privileges and
    /// relaunches; if it is not, `open` fails and we point the user at the
    /// manual download.
    func installViaTrollStore(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else {
            openReleasePage(release)
            return
        }
        // Percent-encode the whole URL as the `url` query value so TrollStore's
        // parser reconstructs it exactly (GitHub asset URLs are otherwise safe,
        // but this is robust against any reserved characters).
        let encoded = ipaURL.absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ipaURL.absoluteString
        guard let url = URL(string: "apple-magnifier://install?url=\(encoded)") else {
            phase = .failed(String(localized: "无法构造安装链接"))
            return
        }
        UIApplication.shared.open(url) { [weak self] success in
            Task { @MainActor in
                self?.phase = success
                    ? .handedOff
                    : .failed(String(localized: "无法唤起 TrollStore，请改用「下载 IPA」手动侧载"))
            }
        }
    }

    /// Non-TrollStore path: download the IPA into Documents (findable in the
    /// Files app under On My iPhone ▸ Meowlody), then open the share sheet so the
    /// user can Save to Files or hand it straight to a signing app.
    func download(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else {
            openReleasePage(release)
            return
        }
        // Single-flight: a second tap/call while downloading is ignored
        // instead of replacing the first download's continuation.
        guard activeDownload == nil else { return }
        if case .downloading = phase { return }
        phase = .downloading(0)
        Task {
            do {
                // A tag may contain "/" and other path characters.
                let safeVersion = release.version.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "-" }
                let localURL = try await downloadIPA(from: ipaURL, filename: "maoyue-\(String(safeVersion)).ipa")
                phase = .readyToInstall(localURL)
                share(localURL)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func openReleasePage(_ release: ReleaseChecker.Release) {
        UIApplication.shared.open(release.url)
    }

    // MARK: - Download (non-TrollStore fallback)

    private func downloadIPA(from url: URL, filename: String) async throws -> URL {
        guard activeDownload == nil else {
            throw NSError(domain: "IOSUpdater", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "正在下载更新，请稍候")])
        }
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: url)
            // The destination filename travels with the task itself, so the
            // delegate never reads shared mutable state.
            task.taskDescription = filename
            activeDownload = (continuation, task, session)
            task.resume()
        }
    }

    /// Resumes the active download's continuation exactly once. The active
    /// slot is cleared before resuming, so the success callback and the
    /// trailing `didCompleteWithError` cannot resume it twice, and a stale
    /// task's callback cannot resume a newer download.
    private func finishDownload(task: URLSessionTask, result: Result<URL, Error>) {
        guard let active = activeDownload, active.task === task else { return }
        activeDownload = nil
        active.session.finishTasksAndInvalidate()
        active.continuation.resume(with: result)
    }

    /// Present the system share sheet for the downloaded IPA. This offers both
    /// "Save to Files" and "Copy to <app>" for any installed signing tool
    /// (全能签 / ESign / AltStore / Sideloadly …) that registers as an `.ipa`
    /// document handler — the direct import path requested in #50. Re-invokable
    /// from the "导入到签名工具" button in the sheet.
    func share(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else { return }
        // Present on top of whatever is frontmost (the update sheet is itself a
        // presented controller).
        var presenter = root
        while let next = presenter.presentedViewController { presenter = next }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad requires a popover anchor.
        if let pop = activity.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                    y: presenter.view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }
}

extension IOSUpdater: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in
            guard self.activeDownload?.task === downloadTask else { return }
            if case .downloading = self.phase { self.phase = .downloading(fraction) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // Move into Documents (findable in Files under On My iPhone ▸ Meowlody via
        // UIFileSharingEnabled) before the temp download is reaped.
        let dir = (try? FileManager.default.url(for: .documentDirectory,
                                                in: .userDomainMask,
                                                appropriateFor: nil,
                                                create: true))
            ?? FileManager.default.temporaryDirectory
        // A 404/500 body downloads "successfully" as an HTML file;
        // handing that to a signing tool as an .ipa only fails there.
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            Task { @MainActor in
                self.finishDownload(task: downloadTask, result: .failure(
                    NSError(domain: "IOSUpdater", code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: String(localized: "下载更新失败（HTTP \(http.statusCode)），请稍后重试")])))
            }
            return
        }
        let dest = dir.appendingPathComponent(downloadTask.taskDescription ?? "maoyue.ipa")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            // The temporary location is reaped when this delegate
            // returns, so it must never be reported as the result.
            Task { @MainActor in
                self.finishDownload(task: downloadTask, result: .failure(error))
            }
            return
        }
        Task { @MainActor in
            self.finishDownload(task: downloadTask, result: .success(dest))
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            self.finishDownload(task: task, result: .failure(error))
        }
    }
}

// MARK: - UI

struct IOSUpdaterSheet: View {
    @StateObject private var updater = IOSUpdater.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 22) {
            switch updater.phase {
            case .checking:
                ProgressView()
                Text("正在检查更新…").foregroundStyle(.secondary)

            case .upToDate:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(.green)
                Text("已是最新版本").font(Theme.Typography.cardTitle)
                Text("当前版本 \(ReleaseChecker.currentVersion)")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                doneButton

            case .available(let release):
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(Theme.accent)
                VStack(spacing: Theme.Spacing.tight) {
                    Text("发现新版本 \(release.version)").font(Theme.Typography.cardTitle)
                    Text("当前版本 \(ReleaseChecker.currentVersion)")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                }
                if let notes = release.notes {
                    ScrollView {
                        Text(notes)
                            .font(Theme.Typography.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 180)
                    .padding(12)
                    .compatGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Text("已装 TrollStore（巨魔）将自动安装；否则用「下载 IPA」手动侧载")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                primaryButton("自动安装（TrollStore）") { updater.installViaTrollStore(release) }
                Button("下载 IPA 手动侧载") { updater.download(release) }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(Theme.accent)
                Button("打开下载页") { updater.openReleasePage(release) }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(Theme.accent)
                HStack(spacing: 28) {
                    Button("忽略此版本") {
                        updater.ignore(release)
                        dismiss()
                    }
                    laterButton
                }
                .buttonStyle(.plain)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)

            case .downloading(let progress):
                ProgressRing(progress: progress)
                Text("正在下载 \(Int(progress * 100))%")
                    .font(Theme.Typography.cardTitle).monospacedDigit()

            case .readyToInstall(let url):
                Image(systemName: "square.and.arrow.down.fill")
                    .font(.system(size: 40)).foregroundStyle(Theme.accent)
                Text("下载完成").font(Theme.Typography.cardTitle)
                Text("已保存到「文件」App ▸ 我的 iPhone ▸ Meowlody。用下方按钮直接导入签名工具（全能签 / ESign 等），或在「文件」里手动打开。")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                primaryButton("导入到签名工具") { updater.share(url) }
                doneButton

            case .handedOff:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(.green)
                Text("已移交 TrollStore 安装").font(Theme.Typography.cardTitle)
                Text("请在 TrollStore 中完成安装").font(Theme.Typography.caption).foregroundStyle(.secondary)
                doneButton

            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40)).foregroundStyle(.orange)
                Text(message).font(Theme.Typography.secondary)
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                doneButton

            case .idle:
                EmptyView()
            }
        }
        .padding(Theme.Spacing.largeSection)
        .frame(maxWidth: .infinity)
        .compatGlassContainer()
        .presentationDetents([.medium, .large])
    }

    private func primaryButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typography.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
        .compatGlassButtonStyle(prominent: true)
        .tint(Theme.accent)
    }

    private var laterButton: some View {
        Button("稍后") {
            IOSUpdater.shared.showSheet = false
            dismiss()
        }
    }

    private var doneButton: some View {
        Button("完成") { dismiss() }
            .compatGlassButtonStyle()
    }
}

/// Circular download-progress ring.
struct ProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(.primary.opacity(0.12), lineWidth: 8)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Theme.accentGradient,
                        style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.2), value: progress)
            Text("\(Int(progress * 100))")
                .font(Theme.Typography.sectionTitle.bold())
                .monospacedDigit()
        }
        .frame(width: 96, height: 96)
    }
}
#endif
