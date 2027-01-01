import CryptoKit
import Foundation
import ImageIO
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 封面分档（创新优化第 3 项）：按显示尺寸选档，不再各表面随手
/// 写死像素。已有 CDN 分档（`resizedImageURL` 各平台 tier）与
/// 解码上限不动，这里只把「显示多大取多大」收成一处口径：
/// 小档给列表行/小图，中档给卡片架子，大档给播放页/海报。
enum CoverImageTier: String, CaseIterable {
    case small, medium, large

    var pixelSize: Int {
        switch self {
        case .small: return 256
        case .medium: return 640
        case .large: return 1536
        }
    }

    /// 显示点数 × 屏幕倍率 = 需要的像素，取能覆盖的最小档；
    /// 超过大档也只取大档（海报最高画质走原有 3000 请求，不降）。
    init(displayPoints: CGFloat, scale: CGFloat) {
        let needed = displayPoints * max(scale, 1)
        if needed <= CGFloat(CoverImageTier.small.pixelSize) {
            self = .small
        } else if needed <= CGFloat(CoverImageTier.medium.pixelSize) {
            self = .medium
        } else {
            self = .large
        }
    }
}

/// 快速滑动时暂停新封面解码、停稳后补图（创新优化第 3 项）。
/// 滚动探针（ScenePreservingScrollView）测到高速滑动时关门，
/// `CachedAsyncImage` 只显示已有内存图/占位、不发起新解码；
/// 停稳约 180ms 后开门，各图自动补载。已在解码的不打断，
/// 当前歌曲大封面等直达调用不经过此门，不受影响。
@MainActor
final class CoverScrollGate: ObservableObject {
    static let shared = CoverScrollGate()
    /// 高速门槛（pt/s）：正常慢滑不暂停，只拦快速甩动。
    static let fastVelocity: CGFloat = 1200
    static let settleInterval: TimeInterval = 0.18

    @Published private(set) var isPaused = false
    private var settleWork: DispatchWorkItem?

    func noteScroll(velocity: CGFloat) {
        guard velocity >= Self.fastVelocity else { return }
        if !isPaused { isPaused = true }
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.isPaused = false
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleInterval, execute: work)
    }
}

/// Two-tier (memory + disk) image cache with in-flight request coalescing.
actor ImageCache {
    static let shared = ImageCache()
    typealias CachedImageHandler = @MainActor @Sendable (PlatformImage) -> Void

    private final class Entry {
        let image: PlatformImage
        let fetchedAt: Date
        init(_ image: PlatformImage, fetchedAt: Date) { self.image = image; self.fetchedAt = fetchedAt }
    }
    private nonisolated(unsafe) let memory = NSCache<NSString, Entry>()
    private nonisolated let lifetime: TimeInterval
    private let maximumDiskBytes: Int64
    private nonisolated let now: @Sendable () -> Date
    private var diskBytes: Int64?
    nonisolated let directory: URL
    private let session: URLSession
    private let offlineArtwork: @Sendable (URL) async -> Data?
    private var generation: UInt64 = 0
    private struct Request {
        let generation: UInt64
        let task: Task<PlatformImage?, Never>
        var preview: PlatformImage?
    }
    private var inflight: [String: Request] = [:]
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?

    init(directory: URL = CodaPaths.imageCache, session: URLSession = .shared,
         lifetime: TimeInterval = 30 * 86_400, maximumDiskBytes: Int64 = 256 * 1_024 * 1_024,
         now: @escaping @Sendable () -> Date = { Date() },
         offlineArtwork: @escaping @Sendable (URL) async -> Data? = { await ImageCache.loadOfflineArtwork(for: $0) }) {
        self.directory = directory
        self.session = session
        self.offlineArtwork = offlineArtwork
        self.lifetime = lifetime
        self.maximumDiskBytes = max(0, maximumDiskBytes)
        self.now = now
        #if os(macOS)
        // Small decoded covers for a large playlist can fit within the byte
        // budget; avoid evicting them after scrolling only a few hundred songs.
        memory.countLimit = 2_000
        #else
        // The explore page alone holds ~24 shelves x 12 windowed covers, plus
        // the home shelves, library and search results; at 384px each cover
        // costs ~0.56 MB decoded, so the old 64 MB budget held only ~110 of
        // them — a few 1024px player artworks (4 MB each) evicted the shelf
        // covers, and every tab re-entry re-read them from disk. 256 MB holds
        // the working set; NSCache still purges under system pressure.
        memory.countLimit = 600
        #endif
        // 128 MB decoded ceiling (was 256): on a 4 GB phone the old
        // budget plus the player/fluid textures pushed the app into
        // jetsam (卡退) while scrolling shelves during playback.
        // Disk cache and decode size are unchanged, so covers stay
        // just as sharp; evicted covers re-read from disk.
        memory.totalCostLimit = 128 * 1024 * 1024
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        // Shed decoded covers the moment the system warns, instead
        // of waiting for NSCache's own purge while the player and
        // fluid background also hold textures.
        let memory = self.memory
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil
        ) { _ in memory.removeAllObjects() }
        #endif
    }

    private static func loadOfflineArtwork(for url: URL) async -> Data? {
        guard let scope = await MainActor.run(body: { AccountStore.shared.offlineScope }) else { return nil }
        return await OfflineMetadataStore.shared.artwork(url: url, scope: scope)
    }

    /// Surface local pixels before waiting for a larger version. The returned
    /// image still prefers the requested resolution, including after reconnect.
    func image(for url: URL, onCachedImage: CachedImageHandler? = nil) async -> PlatformImage? {
        if let cached = cachedImage(for: url) { return cached }
        guard !Task.isCancelled else { return nil }
        let key = url.absoluteString
        let sourceURL = url.imageSourceURL
        let requestGeneration = generation
        if let existing = inflight[key], existing.generation == requestGeneration {
            if let onCachedImage, let preview = existing.preview { await onCachedImage(preview) }
            return await existing.task.value
        }
        // Keep the disk-size accounting warm before the first load.
        if diskBytes == nil { try? trimDisk() }
        // Register the complete load before its first actor hop. Recycled rows
        // requesting the same cover share disk I/O and decoding as well as HTTP.
        //
        // The load itself runs detached: a Task created here inherits this
        // actor and would serialize every disk read, decode and download
        // behind each other, so re-entering a shelf page showed placeholders
        // while a dozen covers queued up one by one. Detached, covers decode
        // in parallel; the actor only guards the in-flight table and the
        // caches, which the detached work reaches with await.
        let offlineArtwork = self.offlineArtwork
        // The task's result is optional: when the network fetch fails the
        // best stale cover is returned, and `nil` when there is none. The
        // type is spelled out because the closure's first returns are
        // non-optional covers, and the compiler otherwise infers a
        // non-optional result and rejects the `return stale` below.
        let task: Task<PlatformImage?, Never> = Task.detached(priority: .userInitiated) { [self] in
            let diskKey = Self.cacheKey(for: sourceURL)
            let exact = self.diskImage(for: diskKey, requestedURL: url)
            let fileURL = directory.appendingPathComponent(diskKey)
            let fetchedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let exact, let fetchedAt, self.isFresh(fetchedAt) {
                // A fresh-but-tiny cached file is a CDN thumbnail that
                // answered a poster request (wrong size token, ignored
                // param=): serving it for 30 days keeps the poster
                // blurry. Revalidate at most hourly — if the CDN really
                // has nothing bigger, the refetch rewrites the same file
                // and the next check is an hour later, not every load.
                let limit = Self.thumbnailLimit(for: url) ?? 0
                // Poster-sized requests revalidate an undersized cached
                // thumbnail after a minute, not an hour: a small preview
                // cached first must not keep the hero blurry all session.
                let undersized = limit >= 512
                    && Self.longestPixelDimension(exact) < min(limit, 1280) * 3 / 5
                    && self.now().timeIntervalSince(fetchedAt) > (limit >= 1024 ? 60 : 3_600)
                if !undersized {
                    self.touch(fileURL)
                    await self.store(exact, url: url, fetchedAt: fetchedAt, generation: requestGeneration)
                    return exact
                }
            }
            // Probe other sizes once per load; a failed network request can
            // reuse this decoded preview instead of repeating the disk probes.
            let resident = memory.object(forKey: url.absoluteString as NSString)
            let preview = resident?.image ?? exact ?? self.cachedVariant(for: url)
            await self.setPreview(key: key, preview: preview, generation: requestGeneration)
            if let onCachedImage, let preview { await onCachedImage(preview) }
            let offline = await offlineArtwork(sourceURL).flatMap { Self.decode($0, for: url) }
            if exact == nil, resident == nil, let offline {
                if Self.thumbnailLimit(for: url).map({ Self.longestPixelDimension(offline) >= $0 }) ?? true {
                    await self.store(offline, url: url, fetchedAt: self.now(), generation: requestGeneration)
                    return offline
                }
                await self.setPreview(key: key, preview: offline, generation: requestGeneration)
                if let onCachedImage { await onCachedImage(offline) }
                // Offline art may be a small retained thumbnail. Keep it as
                // fallback while fetching the actual requested CDN resource.
            }
            let stale = resident?.image ?? exact ?? offline ?? preview
            if sourceURL.isFileURL {
                // Manually chosen Apple avatar etc.: read local file
                // directly; URLSession file loads with cache fragment fail.
                if let data = try? Data(contentsOf: sourceURL),
                   let image = Self.decode(data, for: url) {
                    await self.store(image, url: url, fetchedAt: self.now(), generation: requestGeneration)
                    return image
                }
                return stale
            }
            var request = URLRequest(url: sourceURL)
            if stale != nil { request.cachePolicy = .reloadIgnoringLocalCacheData }
            let session = await self.session
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = Self.decode(data, for: url) else { return stale }
            await self.write(data, to: fileURL, generation: requestGeneration)
            await self.store(image, url: url, fetchedAt: self.now(), generation: requestGeneration)
            return image
        }
        inflight[key] = Request(generation: requestGeneration, task: task, preview: nil)
        let result = await task.value
        if inflight[key]?.generation == requestGeneration { inflight[key] = nil }
        // Smaller fallbacks must not prevent a later resolution upgrade.
        return result
    }

    /// Warm the cache for covers the user is about to see (a shelf window
    /// plus the next one). Fire-and-forget: URLs already in memory or already
    /// loading are skipped, and each load goes through the same disk/network
    /// path as an on-screen load, so a prefetched cover lands in both caches
    /// before its card appears.
    func prefetch(urls: [URL]) {
        // Bounded batches: spawning one detached load per URL
        // let a shelf prefetch (hundreds of covers) download
        // and decode all of them at once — a CPU/memory peak
        // exactly while playback is running. Six at a time
        // still fills the shelf ahead of the scroll.
        // Cap and dedupe: every shelf used to prefetch its own 24
        // covers, so one home load queued 100+ decodes at once.
        var seen = Set<String>()
        let pending = urls.filter {
            seen.insert($0.absoluteString).inserted
                && cachedImage(for: $0) == nil && inflight[$0.absoluteString] == nil
        }.prefix(48)
        guard !pending.isEmpty else { return }
        Task.detached(priority: .utility) { [self] in
            var index = 0
            while index < pending.count {
                // 快速滑动时预取也让路，停稳再继续补（最多等约
                // 3 秒，免得长滑把预取任务一直挂着）。
                var waited = 0
                while await MainActor.run(body: { CoverScrollGate.shared.isPaused }), waited < 20 {
                    try? await Task.sleep(for: .milliseconds(150))
                    waited += 1
                }
                let batch = Array(pending[index..<min(index + 4, pending.count)])
                index += batch.count
                await withTaskGroup(of: Void.self) { group in
                    for url in batch {
                        group.addTask { _ = await self.image(for: url) }
                    }
                }
            }
        }
    }

    /// Record a smaller decoded variant while the requested load is still in
    /// flight, so a second caller joining the same request can show pixels
    /// immediately instead of waiting for the full load.
    private func setPreview(key: String, preview: PlatformImage?, generation: UInt64) {
        guard inflight[key]?.generation == generation else { return }
        inflight[key]?.preview = preview
    }

    private nonisolated func isFresh(_ fetchedAt: Date) -> Bool {
        let age = now().timeIntervalSince(fetchedAt)
        return age >= 0 && age < lifetime
    }

    private func store(_ image: PlatformImage, url: URL, fetchedAt: Date, generation: UInt64) {
        guard self.generation == generation else { return }
        memory.setObject(Entry(image, fetchedAt: fetchedAt), forKey: url.absoluteString as NSString,
                         cost: (image.cgImage.map { $0.width * $0.height * 4 } ?? Int(image.size.width * image.size.height * 4)))
    }

    private nonisolated func touch(_ url: URL) {
        var values = URLResourceValues()
        values.contentAccessDate = now()
        var url = url
        try? url.setResourceValues(values)
    }

    private func write(_ data: Data, to url: URL, generation: UInt64) {
        guard generation == self.generation else { return }
        do {
            let oldSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            touch(url)
            if let diskBytes { self.diskBytes = diskBytes - Int64(oldSize) + Int64(data.count) }
            if diskBytes.map({ $0 > maximumDiskBytes }) ?? true { try trimDisk() }
        } catch {
            // A failed disk write must not prevent displaying the fetched image.
            diskBytes = nil
        }
    }

    private func trimDisk() throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey, .isRegularFileKey])
        let entries = try files.compactMap { url -> (URL, Int64, Date)? in
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentAccessDate ?? values.contentModificationDate ?? .distantPast)
        }
        var bytes = entries.reduce(Int64(0)) { $0 + $1.1 }
        for (url, size, _) in entries.sorted(by: { $0.2 < $1.2 }) where bytes > maximumDiskBytes {
            try FileManager.default.removeItem(at: url)
            bytes -= size
        }
        diskBytes = bytes
    }

    private nonisolated func diskImage(for key: String, requestedURL: URL) -> PlatformImage? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(key)) else { return nil }
        return Self.decode(data, for: requestedURL)
    }

    private static func longestPixelDimension(_ image: PlatformImage) -> Int {
        #if os(macOS)
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 0 }
        #else
        guard let pixels = image.cgImage else { return 0 }
        #endif
        return max(pixels.width, pixels.height)
    }

    private static func thumbnailLimit(for url: URL) -> Int? {
        if let limit = url.localImagePixelLimit { return limit }
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "param" })?.value else { return nil }
        let dimensions = value.split(separator: "y", omittingEmptySubsequences: false)
        guard dimensions.count == 2, let width = Int(dimensions[0]), let height = Int(dimensions[1]),
              width > 0, height > 0 else { return nil }
        return max(width, height)
    }

    /// A CDN size hint is not a decode limit: offline artwork and older cache
    /// variants can contain the original cover. Decode thumbnails on this
    /// actor before SwiftUI displays them, with a bounded pixel allocation.
    private static func decode(_ data: Data, for url: URL) -> PlatformImage? {
        // A cover URL answering with a huge payload (wrong
        // resource, hostile CDN) must not be buffered/decoded
        // whole; real covers are far below this.
        guard data.count <= 48 * 1024 * 1024 else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary) else { return PlatformImage(data: data) }
        // Unbounded covers are decoded here too. `PlatformImage(data:)` defers
        // decoding to the first draw, which lands on the main thread while
        // the page is scrolling.
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        // Cap every decode at 2048px (the largest surface asks
        // for 1536): an original-size cover (8000x8000 from a
        // platform API) otherwise decodes to a ~256 MB bitmap,
        // and parallel shelf loads multiply that into a jetsam
        // kill during playback. A param= hint above the cap is
        // clamped the same way.
        if let limit = thumbnailLimit(for: url) {
            options[kCGImageSourceThumbnailMaxPixelSize] = min(limit, 2048)
        } else if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int {
            options[kCGImageSourceThumbnailMaxPixelSize] =
                min(max(width, height), 2048)
        } else {
            return PlatformImage(data: data)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return thumbnailLimit(for: url) == nil ? PlatformImage(data: data) : nil
        }
        return platformImage(image)
    }

    private static func platformImage(_ image: CGImage) -> PlatformImage {
        #if os(macOS)
        return PlatformImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        #else
        return PlatformImage(cgImage: image)
        #endif
    }

    private static func preview(_ image: PlatformImage, for url: URL) -> PlatformImage? {
        guard let limit = thumbnailLimit(for: url) else { return image }
        #if os(macOS)
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        guard let pixels = image.cgImage else { return nil }
        #endif
        guard max(pixels.width, pixels.height) > limit else { return image }
        let scale = Double(limit) / Double(max(pixels.width, pixels.height))
        let width = max(1, Int(Double(pixels.width) * scale))
        let height = max(1, Int(Double(pixels.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else { return nil }
        #if os(macOS)
        return platformImage(thumbnail)
        #else
        return PlatformImage(cgImage: thumbnail, scale: 1, orientation: image.imageOrientation)
        #endif
    }

    private nonisolated func cachedVariant(for url: URL) -> PlatformImage? {
        // Fragment-bounded URLs (QQ/Kugou/Qishui/unknown CDNs) share one
        // disk file across sizes; a resident decode at another size is
        // still a valid preview while the exact size loads.
        if url.localImagePixelLimit != nil,
           var fragmentComponents = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for size in [1536, 1024, 768, 640, 512, 384, 256, 160, 128, 96] {
                fragmentComponents.fragment = "coda-image-pixels=\(size)"
                guard let candidate = fragmentComponents.url, candidate != url else { continue }
                if let entry = memory.object(forKey: candidate.absoluteString as NSString),
                   let preview = Self.preview(entry.image, for: url) { return preview }
            }
            return nil
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.contains(where: { $0.name == "param" }) == true else { return nil }
        let otherItems = components.queryItems?.filter { $0.name != "param" } ?? []
        // Sizes used by app surfaces, including existing on-disk caches from
        // before cross-size fallback. Probe largest first without a disk scan.
        let sizes = [1024, 768, 640, 512, 384, 256, 160, 128, 120, 96, 80, 64, 48]
        for size in [nil] + sizes.map(Optional.some) {
            components.queryItems = otherItems + (size.map { [URLQueryItem(name: "param", value: "\($0)y\($0)")] } ?? [])
            if components.queryItems?.isEmpty == true { components.queryItems = nil }
            guard let candidate = components.url, candidate != url else { continue }
            if let entry = memory.object(forKey: candidate.absoluteString as NSString),
               let preview = Self.preview(entry.image, for: url) { return preview }
            let key = Self.cacheKey(for: candidate)
            if let image = diskImage(for: key, requestedURL: url) { return image }
        }
        return nil
    }

    func usage() throws -> CacheUsage {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = files.reduce(Int64(0)) { total, file in
            total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return CacheUsage(bytes: bytes)
    }

    /// Existing views may finish loading their image, but requests started
    /// before the clear cannot refill either disk or memory caches afterwards.
    func clear() throws {
        generation += 1
        diskBytes = 0
        memory.removeAllObjects()
        if FileManager.default.fileExists(atPath: directory.path) {
            let info = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw OfflineAudioError.invalidResource }
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Synchronous in-memory lookup — safe off the actor (`NSCache` is
    /// thread-safe). Returns nil unless the image is resident in memory; use
    /// `image(for:)` for disk/network loads.
    nonisolated func cachedImage(for url: URL) -> PlatformImage? {
        // Hashing is only necessary for disk filenames, not hot row lookups.
        guard let entry = memory.object(forKey: url.absoluteString as NSString), isFresh(entry.fetchedAt) else { return nil }
        return entry.image
    }

    private static func cacheKey(for url: URL) -> String {
        let digest = Insecure.MD5.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Keep pixels bound to their source, even while SwiftUI reuses a view for a
/// different URL or a cancelled request finishes after the next one starts.
struct CachedImageState {
    private(set) var url: URL?
    private var image: PlatformImage?

    init(url: URL? = nil, image: PlatformImage? = nil) {
        self.url = url
        self.image = image
    }

    func image(for url: URL?) -> PlatformImage? {
        guard let url, self.url == url else { return nil }
        return image
    }

    mutating func finish(_ image: PlatformImage?, for url: URL) {
        guard self.url == url else { return }
        self.image = image
    }
}

/// AsyncImage replacement backed by `ImageCache`, with a crossfade reveal.
///
/// `displayPoints` 给了就按显示尺寸选小/中/大档取图（见
/// `CoverImageTier`）；`identityKey` 是封面身份键（含专辑/时长，
/// 见 `CoverFallbackResolver.coverIdentityKey`），行复用换了歌
/// 就不许再显示上一首的图，哪怕 URL 恰好相同。快速滑动时
/// （`CoverScrollGate` 关门）只显示已有内存图，停稳后自动补载。
struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    var animated: Bool = true
    var displayPoints: CGFloat?
    var identityKey: String?
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var imageState: CachedImageState
    @State private var lastIdentityKey: String?
    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var scrollGate = CoverScrollGate.shared

    init(url: URL?, animated: Bool = true, displayPoints: CGFloat? = nil,
         identityKey: String? = nil,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.animated = animated
        self.displayPoints = displayPoints
        self.identityKey = identityKey
        self.placeholder = placeholder
        // Seed from the in-memory cache so a re-created view (e.g. the iOS 26
        // tab-bar accessory rebuilt on a tab switch, #46) shows already-decoded
        // artwork immediately instead of flashing the placeholder.
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        _imageState = State(initialValue: CachedImageState(url: url, image: seeded))
        _lastIdentityKey = State(initialValue: identityKey)
    }

    /// 按显示尺寸选档后的实际取图 URL；没给显示尺寸就用原 URL
    /// （调用方已按表面定好像素的走原路，不二次改档）。
    private var effectiveURL: URL? {
        guard let url else { return nil }
        guard let displayPoints, displayPoints > 0 else { return url }
        let tier = CoverImageTier(displayPoints: displayPoints, scale: displayScale)
        return url.absoluteString.resizedImageURL(tier.pixelSize) ?? url
    }

    private struct LoadKey: Equatable {
        let url: URL?
        let identityKey: String?
        let paused: Bool
    }

    var body: some View {
        // A reused row keeps its State. Resolve an already decoded cover
        // synchronously when the URL changes, before the new task runs.
        // 身份键变了（换了歌）时旧图一帧都不许露。
        let url = effectiveURL
        let image = lastIdentityKey == identityKey
            ? (imageState.image(for: url) ?? url.flatMap({ ImageCache.shared.cachedImage(for: $0) }))
            : url.flatMap({ ImageCache.shared.cachedImage(for: $0) })
        ZStack {
            // Without a crossfade the placeholder is fully covered once the
            // cover is present; skip drawing it under every scrolling row.
            if image == nil || animated {
                placeholder()
            }
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(animated ? .opacity.animation(.easeIn(duration: 0.22)) : .identity)
            }
        }
        .task(id: LoadKey(url: url, identityKey: identityKey, paused: scrollGate.isPaused)) {
            guard let url else {
                imageState = CachedImageState()
                lastIdentityKey = identityKey
                return
            }
            if lastIdentityKey != identityKey {
                imageState = CachedImageState(url: url, image: nil)
                lastIdentityKey = identityKey
            }
            // Synchronous memory hit first — no actor hop, no placeholder frame.
            let memoryHit = ImageCache.shared.cachedImage(for: url)
            if imageState.url != url || memoryHit != nil {
                imageState = CachedImageState(url: url, image: memoryHit)
            }
            // 快速滑动中不发起新解码：已有图照常显示，没有就先
            // 占位；停稳开门后 task 以 paused=false 重跑补图。
            if scrollGate.isPaused { return }
            // A resident undersized decode (CDN thumbnail that answered
            // a poster request) must not lock the surface blurry for
            // the whole session: fall through to the cache load, which
            // revalidates it (hourly at most).
            if let memoryHit {
                let paramValue: String? = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "param" })?.value
                let paramLimit: Int? = paramValue.flatMap { value in
                    value.split(separator: "y").first.flatMap { Int($0) }
                }
                let limit: Int = url.localImagePixelLimit ?? paramLimit ?? 0
                let undersized = limit >= 512
                    && max(memoryHit.size.width, memoryHit.size.height) < CGFloat(min(limit, 1280) * 3 / 5)
                guard undersized else { return }
            }
            let cached = await ImageCache.shared.image(for: url) { preview in
                guard !Task.isCancelled else { return }
                imageState.finish(preview, for: url)
            }
            guard !Task.isCancelled, let cached else { return }
            imageState.finish(cached, for: url)
        }
    }
}

extension CachedAsyncImage where Placeholder == AnyView {
    /// Default placeholder: a quiet neutral fill with a music note.
    init(url: URL?, animated: Bool = true, displayPoints: CGFloat? = nil,
         identityKey: String? = nil) {
        self.init(url: url, animated: animated, displayPoints: displayPoints,
                  identityKey: identityKey) {
            AnyView(
                ZStack {
                    Rectangle().fill(.quaternary.opacity(0.5))
                    Image(systemName: "music.note")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.quaternary)
                }
            )
        }
    }
}
