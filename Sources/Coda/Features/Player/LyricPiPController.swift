#if os(iOS)
import AVFoundation
import AVKit
import Combine
import CoreMedia
import UIKit

/// 画中画悬浮歌词（PiP 小窗歌词跟唱，iOS 16+）。
///
/// 用 `AVPictureInPictureController` 的 sample-buffer 内容源把歌词画成
/// 视频帧：当前句大字、下一句小字、顶部歌名/歌手。约 2fps 入队一帧，
/// 但只有内容变化（换行/切歌/歌词到达）时才真正重绘像素缓冲，平时
/// 复用上一帧重新包装入队，保持小窗存活又不烧 CPU。
///
/// 宿主层挂载方式（选 keyWindow，不用 SwiftUI 宿主视图）：播放页被
/// 关掉时 SwiftUI 宿主会随页面一起销毁，PiP 源层没了小窗就断；挂在
/// keyWindow 上则与页面生命周期解耦，关播放页、切到别的 App 小窗都
/// 还在，停止时再摘掉。宿主视图 alpha 0.01、不接收触摸：系统要求
/// 源层在视图层级里且不能是 hidden，近透明是悬浮歌词类 App 的通行
/// 做法，0.01 的深蓝在深色播放页上基本看不见（真机待验）。
///
/// 后台：Info.plist 的 UIBackgroundModes 已有 audio（另有
/// screen-capture），PiP 悬浮歌词不需要新增后台模式，故不改 plist。
///
/// 失败不装死：启动失败自动用可见宿主重试一次，再失败把原因
/// 写进 lastErrorMessage 由页面弹窗告知（旧版静默放弃，用户只
/// 看到按钮没用）。播放本身不受影响。所有方法只在主线程调用（按钮、Timer、AVKit 委托
/// 回调都在主线程），与 PlayerService 的用法一致。
@MainActor
final class LyricPiPController: NSObject, ObservableObject {
    static let shared = LyricPiPController()

    /// 设备/系统是否支持画中画。不支持时入口按钮禁用并说明。
    nonisolated static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// 小窗已启动（willStart/didStart 后为 true，willStop 后为 false）。
    @Published private(set) var isActive = false
    /// 已点启动、正在等系统把小窗开出来（按钮先亮起来给反馈）。
    @Published private(set) var isStarting = false
    /// 启动失败原因（页面弹窗显示），nil 表示无错误。
    @Published private(set) var lastErrorMessage: String?
    func clearError() { lastErrorMessage = nil }
    private var startAttempt = 0

    private var player: PlayerService { .shared }

    private var hostView: UIView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var timebase: CMTimebase?
    private var pipController: AVPictureInPictureController?
    private var possibleCancellable: AnyCancellable?
    private var possibleTimeout: DispatchWorkItem?
    private var didRequestStart = false

    private var timer: Timer?
    /// 上一帧像素缓冲 + 内容签名：签名不变就不重绘，只重新包装入队。
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastContentKey: String?
    private var lastTrackKey: String?

    private static let renderSize = CGSize(width: 640, height: 360)
    private static let hostSize = CGSize(width: 320, height: 180)

    private override init() { super.init() }

    // MARK: - Public control

    func toggle() {
        if isActive || isStarting {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isActive, !isStarting else { return }
        lastErrorMessage = nil
        startAttempt = 0
        beginStart()
    }

    private func beginStart() {
        guard Self.isSupported else {
            lastErrorMessage = "这台设备不支持画中画，小窗歌词开不了。"
            return
        }
        guard let window = Self.keyWindow else {
            lastErrorMessage = "没找到可挂小窗的窗口，请回播放页再点一次。"
            return
        }
        startAttempt += 1
        // 宿主必须真可见：旧版 alpha 0.01 近透明，系统判定源层
        // 不可见，isPictureInPicturePossible 一直 false，3 秒后
        // 静默放弃——按钮点了没反应就是这个。改成右下角可见的
        // 小预览（不挡触摸），小窗启动后系统接管源层；启动
        // 失败重试时同样可见，不再用透明宿主。
        let hostSize = CGSize(width: 180, height: 101)
        let host = UIView(frame: CGRect(
            x: window.bounds.width - hostSize.width - 16,
            y: window.bounds.height - hostSize.height - 120,
            width: hostSize.width, height: hostSize.height))
        host.alpha = 1
        host.layer.cornerRadius = 12
        host.layer.masksToBounds = true
        host.isUserInteractionEnabled = false
        host.backgroundColor = .black
        window.addSubview(host)
        hostView = host

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = host.bounds
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        host.layer.addSublayer(layer)
        displayLayer = layer

        // controlTimebase 锚到歌曲进度：小窗的播放/暂停/快进快退与
        // 歌曲时间轴一致，帧的 PTS 也取自它。
        var createdTimebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: nil,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &createdTimebase)
        guard status == noErr, let createdTimebase else {
            failStart(reason: "小窗时钟创建失败")
            return
        }
        timebase = createdTimebase
        layer.controlTimebase = createdTimebase
        syncTimebase(force: true)

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.requiresLinearPlayback = false
        pipController = controller

        lastContentKey = nil
        lastTrackKey = player.currentTrack?.playbackIdentityKey
        // 先入一帧再启动：小窗打开时立刻有歌词，不会先黑一下。
        enqueueCurrentFrame(displayImmediately: true)
        startTimer()

        isStarting = true
        didRequestStart = false
        if controller.isPictureInPicturePossible {
            requestStart(controller)
        } else {
            // 源层刚挂上层级时 isPictureInPicturePossible 可能还没
            // 变 true，等它变 true 再启动；3 秒还没好就静默放弃，
            // 不留一个永远“启动中”的状态。
            possibleCancellable = controller
                .publisher(for: \.isPictureInPicturePossible)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak controller] possible in
                    guard possible else { return }
                    Task { @MainActor [weak self, weak controller] in
                        guard let self, let controller,
                              self.isStarting, !self.didRequestStart else { return }
                        self.requestStart(controller)
                    }
                }
            let timeout = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isStarting, !self.isActive,
                          !self.didRequestStart else { return }
                    self.failStart(reason: "系统一直没让小窗启动")
                }
            }
            possibleTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        }
    }

    func stop() {
        if let pipController, pipController.isPictureInPictureActive {
            // 等 didStop 再摘宿主，避免关窗动画中途源层消失。
            pipController.stopPictureInPicture()
        } else {
            cleanup()
        }
    }

    private func requestStart(_ controller: AVPictureInPictureController) {
        didRequestStart = true
        possibleCancellable = nil
        possibleTimeout?.cancel()
        possibleTimeout = nil
        enqueueCurrentFrame(displayImmediately: true)
        controller.startPictureInPicture()
    }

    /// 启动失败：先自动重试一次（重挂可见宿主+重入帧），
    /// 再失败把原因告诉用户，不静默装死。
    private func failStart(reason: String) {
        let attempt = startAttempt
        cleanup()
        if attempt < 2 {
            startAttempt = attempt
            beginStart()
        } else {
            lastErrorMessage = "画中画小窗没开起来（\(reason)）。可到系统设置里确认画中画已开启，再点一次。"
        }
    }

    private func cleanup() {
        timer?.invalidate()
        timer = nil
        possibleCancellable = nil
        possibleTimeout?.cancel()
        possibleTimeout = nil
        didRequestStart = false
        isStarting = false
        isActive = false
        pipController?.delegate = nil
        pipController = nil
        displayLayer?.flushAndRemoveImage()
        displayLayer?.removeFromSuperlayer()
        displayLayer = nil
        timebase = nil
        hostView?.removeFromSuperview()
        hostView = nil
        lastPixelBuffer = nil
        lastContentKey = nil
        lastTrackKey = nil
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
    }

    // MARK: - Frame pump (~2fps)

    private func startTimer() {
        timer?.invalidate()
        // .common 模式：滚动/拖动进度条时也不停；App 在后台靠 audio
        // 后台模式保活，主 runloop 的 Timer 照常触发。暂停且退到
        // 后台进程可能被挂起，此时小窗是静态帧，无需刷新。
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        // 切歌：清掉已排队的旧帧，下一帧立刻是新歌（≤0.5s 内更新）。
        let trackKey = player.currentTrack?.playbackIdentityKey
        if trackKey != lastTrackKey {
            lastTrackKey = trackKey
            lastContentKey = nil
            displayLayer?.flush()
            syncTimebase(force: true)
        } else {
            syncTimebase(force: false)
        }
        enqueueCurrentFrame(displayImmediately: !player.isPlaying)
    }

    /// 把 timebase 对齐到歌曲进度。force 时无条件重锚；平时只在
    /// 漂移明显（seek/切歌/暂停恢复）或速率不一致时纠正，避免每
    /// 0.5s 重锚造成帧 PTS 跳动。
    private func syncTimebase(force: Bool) {
        guard let timebase else { return }
        let live = player.livePlaybackTime
        let rate: Float64 = player.isPlaying ? 1 : 0
        let current = CMTimebaseGetTime(timebase).seconds
        let drifted = !current.isFinite || abs(current - live) > 1.5
        guard force || drifted || CMTimebaseGetRate(timebase) != rate else { return }
        if drifted, !force {
            // seek 后旧的排队帧 PTS 已对不上，清掉防闪旧歌词。
            displayLayer?.flush()
        }
        CMTimebaseSetRateAndAnchorTime(
            timebase,
            rate: rate,
            anchorTime: CMTime(seconds: max(live, 0), preferredTimescale: 600),
            immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    // MARK: - Content

    private struct FrameContent {
        var title: String
        var current: String
        var next: String
        var key: String { "\(title)\u{1}\(current)\u{1}\(next)" }
    }

    private func currentContent() -> FrameContent {
        let track = player.currentTrack
        let title: String
        if let track {
            title = track.artistNames.isEmpty
                ? track.name
                : "\(track.name) · \(track.artistNames)"
        } else {
            title = "Meowlody"
        }

        guard let lyrics = player.lyrics, !lyrics.lines.isEmpty else {
            let fallback = (player.lyrics?.isInstrumental == true)
                ? "纯音乐，请欣赏" : "暂无歌词"
            return FrameContent(title: title,
                                current: track?.name ?? "Meowlody",
                                next: fallback)
        }

        let lines = lyrics.lines
        if let index = activeLineIndex(lines: lines), lines.indices.contains(index) {
            let current = lines[index].text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let next = index + 1 < lines.count
                ? lines[index + 1].text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            return FrameContent(title: title,
                                current: current.isEmpty ? "♪" : current,
                                next: next)
        }
        // 前奏（第一句还没到）：大字放歌名，小字预告第一句。
        let first = lines.first?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return FrameContent(title: title,
                            current: track?.name ?? "Meowlody",
                            next: first)
    }

    /// 当前行：优先歌词游标（与播放页高亮同一来源，含逐字/提前量/
    /// 时间偏移的全部规则）；游标为空或越界时按播放时间兜底计算。
    private func activeLineIndex(lines: [LyricLine]) -> Int? {
        if let index = player.lyricsCursor.activeIndex,
           lines.indices.contains(index) {
            return index
        }
        let time = player.livePlaybackTime + player.lyricsTimeOffset + 0.2
        var result: Int?
        for (index, line) in lines.enumerated() {
            if line.time <= time {
                result = index
            } else {
                break
            }
        }
        return result
    }

    // MARK: - Rendering + enqueue

    private func enqueueCurrentFrame(displayImmediately: Bool) {
        guard let displayLayer, let timebase else { return }

        let content = currentContent()
        if content.key != lastContentKey || lastPixelBuffer == nil {
            guard let buffer = Self.render(content) else { return }
            lastPixelBuffer = buffer
            lastContentKey = content.key
        }
        guard let pixelBuffer = lastPixelBuffer else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
            syncTimebase(force: true)
        }

        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription) == noErr,
            let formatDescription else { return }

        // PTS 取 timebase 当前时间（播放时略提前 0.08s 入队，避免帧
        // 到达时已经“迟到”被丢弃；歌词提前 0.08s 无感）。
        var pts = CMTimebaseGetTime(timebase)
        if player.isPlaying {
            pts = CMTimeAdd(pts, CMTime(seconds: 0.08, preferredTimescale: 600))
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: 0.5, preferredTimescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)

        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer) == noErr,
            let sampleBuffer else { return }

        if displayImmediately,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(
               sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            // 暂停时 timebase 速率 0、PTS 不前进，靠 DisplayImmediately
            // 才能让 seek/换行后的新帧立刻上屏。
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }

        // 入队失败静默：下一 tick 会再试，绝不影响播放本身。
        displayLayer.enqueue(sampleBuffer)
    }

    /// 把一帧歌词画进 640×360 的 BGRA 像素缓冲：品牌蓝渐变底、
    /// 顶部歌名小字、当前句大字居中、下一句小字变暗。
    private static func render(_ content: FrameContent) -> CVPixelBuffer? {
        let width = Int(renderSize.width)
        let height = Int(renderSize.height)
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        guard CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
            let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }

        // CGContext 原点在左下，翻转后按 UIKit 坐标（左上原点）画，
        // NSString 的 draw 才能直接用。
        context.translateBy(x: 0, y: renderSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        // 品牌蓝 #1A6EE0 向深蓝的对角渐变。
        let colors = [
            UIColor(red: CGFloat(0x1A) / 255, green: CGFloat(0x6E) / 255, blue: CGFloat(0xE0) / 255,
                    alpha: 1).cgColor,
            UIColor(red: CGFloat(0x08) / 255, green: CGFloat(0x24) / 255, blue: CGFloat(0x52) / 255,
                    alpha: 1).cgColor,
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(
                gradient,
                start: .zero,
                end: CGPoint(x: renderSize.width, y: renderSize.height),
                options: [])
        } else {
            context.setFillColor(UIColor(red: CGFloat(0x0E) / 255, green: CGFloat(0x3A) / 255,
                                         blue: CGFloat(0x73) / 255, alpha: 1).cgColor)
            context.fill(CGRect(origin: .zero, size: renderSize))
        }

        let margin: CGFloat = 36
        let textWidth = renderSize.width - margin * 2

        drawCentered(content.title,
                     font: .systemFont(ofSize: 24, weight: .semibold),
                     color: UIColor.white.withAlphaComponent(0.85),
                     in: CGRect(x: margin, y: 24, width: textWidth, height: 34),
                     maxLines: 1)

        // 当前句：46pt 起，长句逐步缩小字号塞进 128pt 高的区域，
        // 最小 28pt，仍塞不下就截断（不溢出小窗）。
        var currentFontSize: CGFloat = 46
        while currentFontSize > 28,
              measuredHeight(content.current,
                             font: .systemFont(ofSize: currentFontSize,
                                               weight: .bold),
                             width: textWidth) > 128 {
            currentFontSize -= 4
        }
        drawCentered(content.current,
                     font: .systemFont(ofSize: currentFontSize, weight: .bold),
                     color: .white,
                     in: CGRect(x: margin, y: 84, width: textWidth, height: 140),
                     maxLines: 3)

        if !content.next.isEmpty {
            drawCentered(content.next,
                         font: .systemFont(ofSize: 26, weight: .medium),
                         color: UIColor.white.withAlphaComponent(0.55),
                         in: CGRect(x: margin, y: 272, width: textWidth,
                                    height: 68),
                         maxLines: 2)
        }
        return pixelBuffer
    }

    private static func paragraphStyle(maxLines: Int) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = maxLines == 1 ? .byTruncatingTail : .byWordWrapping
        return style
    }

    private static func measuredHeight(_ text: String, font: UIFont,
                                       width: CGFloat) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle(maxLines: 3),
        ]
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes, context: nil)
        return ceil(rect.height)
    }

    private static func drawCentered(_ text: String, font: UIFont,
                                     color: UIColor, in rect: CGRect,
                                     maxLines: Int) {
        guard !text.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle(maxLines: maxLines),
        ]
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: rect.width,
                         height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes, context: nil)
        let drawHeight = min(ceil(measured.height), rect.height)
        let drawRect = CGRect(
            x: rect.minX,
            y: rect.minY + (rect.height - drawHeight) / 2,
            width: rect.width,
            height: drawHeight)
        (text as NSString).draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading,
                      .truncatesLastVisibleLine],
            attributes: attributes, context: nil)
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension LyricPiPController: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        isStarting = false
        isActive = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        isStarting = false
        isActive = true
        enqueueCurrentFrame(displayImmediately: true)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        failStart(reason: error.localizedDescription)
    }

    func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        isActive = false
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        cleanup()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void) {
        // 点小窗回 App：重开播放页（showNowPlaying 是播放页的
        // 呈现开关），而不是落回随便哪个界面。
        if player.currentTrack != nil {
            player.showNowPlaying = true
        }
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension LyricPiPController: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController)
        -> CMTimeRange {
        let duration = player.duration
        guard duration > 0, duration.isFinite else {
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        }
        return CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController) -> Bool {
        !player.isPlaying
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        // 渲染尺寸固定 640×360，小窗缩放由系统等比处理；补一帧
        // 立即显示，避免缩放后短暂黑屏。
        enqueueCurrentFrame(displayImmediately: true)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool) {
        // 小窗上的播放/暂停直接走现有播放服务，不另造播放状态。
        if playing != player.isPlaying {
            player.togglePlayPause()
        }
        syncTimebase(force: true)
        enqueueCurrentFrame(displayImmediately: true)
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void) {
        let target = max(0, player.livePlaybackTime + skipInterval.seconds)
        player.seek(to: target)
        displayLayer?.flush()
        syncTimebase(force: true)
        enqueueCurrentFrame(displayImmediately: true)
        completionHandler()
    }
}
#endif
