import Combine
import Foundation
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// 本机性能记录（创新优化第 1 项，2027-01-01 预览批准落地）。
///
/// 默认关。关时零开销：不启动 CADisplayLink、不挂内存警告观察、
/// 不写盘；各入口只做一次布尔判断就返回。打开后才在本机记录：
/// 切页 / 胶囊展开到下一帧的耗时、掉帧汇总、内存警告、最后操作
/// （卡退前最后一步）。记录只存本机文件，不上传；设置「维护与
/// 诊断」里可查看、导出、清空。掉帧用 CADisplayLink 实测帧间隔，
/// 测不到就不记，绝不编数字。
@MainActor
final class PerformanceLog: ObservableObject {
    static let shared = PerformanceLog()

    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        let date: Date
        /// 类别：操作 / 切页 / 胶囊 / 掉帧 / 内存警告 / 记录开关。
        let kind: String
        let detail: String
        /// 实测耗时（毫秒）；没有可测耗时时为 nil，不填假数。
        let durationMS: Double?
    }

    private static let enabledKey = "meowlody.performanceLog.enabled"
    private static let maximumEntries = 300

    @Published private(set) var isEnabled: Bool
    @Published private(set) var entries: [Entry] = []

    private var loadedFromDisk = false
    /// 等下一帧落定的计时（切页 / 胶囊展开的首帧耗时）。
    private var pendingMeasurements: [(kind: String, detail: String, start: TimeInterval)] = []

    #if os(iOS)
    private var displayLink: CADisplayLink?
    private var linkTarget: LinkTarget?
    private var memoryWarningObserver: NSObjectProtocol?
    private var lastFrameTimestamp: TimeInterval = 0
    private var frameWindowStart: TimeInterval = 0
    private var windowFrames = 0
    private var windowDropped = 0
    private var windowWorstMS: Double = 0
    #endif

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        // 上次开着记录时卡退：这次启动仍是开的，读回旧记录，
        // 最后一条就是卡退前的最后操作。默认关时不读文件。
        if isEnabled {
            loadFromDisk()
            startMonitoring()
        }
    }

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            isEnabled = true
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            loadFromDisk()
            startMonitoring()
            record(kind: "记录开关", detail: "性能记录已开启（\(Self.appVersionText)）")
        } else {
            // 先记下关闭这一条再停，导出时能看出记录到哪停的。
            record(kind: "记录开关", detail: "性能记录已关闭")
            isEnabled = false
            UserDefaults.standard.set(false, forKey: Self.enabledKey)
            stopMonitoring()
            pendingMeasurements = []
        }
    }

    /// 设置页打开时读回已有记录（关着也能看上次的、导出、清空）。
    func refreshFromDisk() {
        loadFromDisk()
    }

    func clear() {
        entries = []
        loadedFromDisk = true
        try? FileManager.default.removeItem(at: Self.fileURL)
    }

    var lastEntry: Entry? { entries.last }

    // MARK: - 记录入口（关时立即返回）

    /// 记一次操作，并量它到下一帧呈现的耗时（切页 / 胶囊展开）。
    /// 耗时口径：状态变更被观察到的时刻 → 下一帧 displayLink
    /// 回调，是首帧耗时，不是整段动画时长，导出文案里写明。
    func noteAction(kind: String, detail: String) {
        guard isEnabled else { return }
        record(kind: "操作", detail: detail)
        pendingMeasurements.append((kind: kind, detail: detail,
                                    start: ProcessInfo.processInfo.systemUptime))
        #if !os(iOS)
        // 没有 displayLink 的平台：下一轮主线程空转时落定。
        DispatchQueue.main.async { [weak self] in self?.flushPendingMeasurements() }
        #endif
    }

    func record(kind: String, detail: String, durationMS: Double? = nil) {
        guard isEnabled else { return }
        entries.append(Entry(id: UUID(), date: Date(), kind: kind,
                             detail: detail, durationMS: durationMS))
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
        // 掉帧每秒一条：合并写盘，别主线程同步原子写堵点按；
        // 操作/开关等关键条目仍立即落盘保卡退前最后一步。
        if kind == "掉帧" { schedulePersist() } else { persist() }
    }

    private func flushPendingMeasurements() {
        guard isEnabled, !pendingMeasurements.isEmpty else {
            pendingMeasurements = []
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let pending = pendingMeasurements
        pendingMeasurements = []
        for item in pending {
            record(kind: item.kind,
                   detail: "\(item.detail)（到下一帧）",
                   durationMS: (now - item.start) * 1000)
        }
    }

    // MARK: - 导出

    /// 生成可分享的文本文件（用户点导出时才写临时文件）。
    func makeExportFile() -> URL? {
        loadFromDisk()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines = [
            "Meowlody 性能记录（本机记录，未上传）",
            "版本：\(Self.appVersionText)",
            "导出时间：\(formatter.string(from: Date()))",
            "记录条数：\(entries.count)",
            "说明：切页/胶囊耗时为状态变更到下一帧的首帧耗时；掉帧为 CADisplayLink 实测帧间隔汇总。",
            "",
        ]
        if entries.isEmpty {
            lines.append("暂无记录。先在设置「维护与诊断」打开性能记录，用一阵再回来导出。")
        }
        for entry in entries {
            var line = "[\(formatter.string(from: entry.date))] \(entry.kind) · \(entry.detail)"
            if let durationMS = entry.durationMS {
                line += String(format: " · %.1f ms", durationMS)
            }
            lines.append(line)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Meowlody性能记录.txt")
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    static var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "未知版本"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: - 监测（仅开启时）

    private func startMonitoring() {
        #if os(iOS)
        guard displayLink == nil else { return }
        let target = LinkTarget(owner: self)
        linkTarget = target
        let link = CADisplayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastFrameTimestamp = 0
        frameWindowStart = 0
        windowFrames = 0
        windowDropped = 0
        windowWorstMS = 0
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.record(kind: "内存警告", detail: "系统发出内存警告")
            }
        }
        #endif
    }

    private func stopMonitoring() {
        #if os(iOS)
        displayLink?.invalidate()
        displayLink = nil
        linkTarget = nil
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
            self.memoryWarningObserver = nil
        }
        #endif
    }

    #if os(iOS)
    fileprivate func handleFrame(_ link: CADisplayLink) {
        guard isEnabled else { return }
        flushPendingMeasurements()
        let timestamp = link.timestamp
        defer { lastFrameTimestamp = timestamp }
        guard lastFrameTimestamp > 0 else {
            frameWindowStart = timestamp
            return
        }
        let interval = timestamp - lastFrameTimestamp
        // link.duration 是标称帧间隔（60Hz 约 16.7ms，120Hz 约 8.3ms）。
        let nominal = link.duration > 0 ? link.duration : 1.0 / 60.0
        windowFrames += 1
        windowWorstMS = max(windowWorstMS, interval * 1000)
        if interval > nominal * 1.5 {
            windowDropped += max(1, Int((interval / nominal).rounded()) - 1)
        }
        // 每秒汇总一次；这一秒没掉帧就不写，文件里只留有问题的时间段。
        if timestamp - frameWindowStart >= 1 {
            if windowDropped > 0 {
                record(kind: "掉帧",
                       detail: "1 秒内 \(windowFrames) 帧，掉 \(windowDropped) 帧，最长帧间隔 \(String(format: "%.1f", windowWorstMS)) ms")
            }
            frameWindowStart = timestamp
            windowFrames = 0
            windowDropped = 0
            windowWorstMS = 0
        }
    }

    @MainActor
    private final class LinkTarget: NSObject {
        weak var owner: PerformanceLog?
        init(owner: PerformanceLog) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) { owner?.handleFrame(link) }
    }
    #endif

    // MARK: - 本机文件

    private static var fileURL: URL {
        CodaPaths.applicationSupport.appendingPathComponent("performance-log.json")
    }

    private func loadFromDisk() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = try? Data(contentsOf: Self.fileURL),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        entries = decoded
    }

    private var persistWork: DispatchWorkItem?
    private func schedulePersist() {
        persistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persist() }
        persistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func persist() {
        // 同步小文件写入：卡退前最后一条也要落盘，异步写可能来不及。
        let directory = CodaPaths.applicationSupport
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }
}
