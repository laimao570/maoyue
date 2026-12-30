import Foundation
import Combine

@MainActor
final class HomeDiscoveryModel: ObservableObject {
    static let shared = HomeDiscoveryModel()
    typealias Content = HomeDiscoveryContent
    typealias Slot = HomeDiscoverySlot

    @Published private(set) var contents: [Slot: Content] = [:]
    @Published private(set) var failedSlots: Set<Slot> = []
    /// Per-slot diagnosable failure copy, shown in that shelf only.
    @Published private(set) var slotErrors: [Slot: String] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var loadingSlots = Set(Slot.allCases)
    private var authentication: String?
    private var request: UUID?
    private var fetchedAt: Date?
    private let fetchHome: (Bool) async throws -> [Slot: Content]
    private let fetchPlaylists: (Bool) async throws -> [PlaylistSummary]
    private let availableSlots: () -> [Slot]
    private let fetchSongs: (Int) async throws -> [Track]

    init(fetchHome: @escaping (Bool) async throws -> [Slot: Content] = { try await NeteaseAPI.homeDiscovery(refresh: $0) },
         fetchPlaylists: @escaping (Bool) async throws -> [PlaylistSummary] = { loggedIn in
             // Apple has one recommendation read; running it twice through
             // both routes would also replace its diagnosable error with a
             // generic network failure.
             if MusicProviderContext.shared.current == .apple {
                 return try await PlatformMusicAPI.shared.recommendedPlaylists(limit: 30)
             }
             async let general = NeteaseAPI.personalizedPlaylists(limit: 30)
             let daily = loggedIn ? try? await NeteaseAPI.recommendResource() : nil
             let common = try? await general
             guard daily != nil || common != nil else { throw URLError(.cannotLoadFromNetwork) }
             var seen = Set<Int>()
             return ((daily ?? []) + (common ?? [])).filter { seen.insert($0.id).inserted }
         },
         fetchSongs: @escaping (Int) async throws -> [Track] = { try await NeteaseAPI.homeTopSongs(areaID: $0) },
         availableSlots: @escaping () -> [Slot] = { MusicProviderContext.shared.current.homeDiscoverySlots }) {
        self.fetchHome = fetchHome
        self.fetchPlaylists = fetchPlaylists
        self.fetchSongs = fetchSongs
        self.availableSlots = availableSlots
    }

    func load(loggedIn: Bool, force: Bool = false, now: Date = Date()) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            contents = [:]; failedSlots = []; slotErrors = [:]; fetchedAt = nil; request = nil
        }
        // Same account: contents keep showing the last successful shelves
        // while refreshing, and a failed slot never clears the others.
        if !force {
            guard request == nil else { return }
            if failedSlots.isEmpty, let fetchedAt, now.timeIntervalSince(fetchedAt) >= 0,
               now.timeIntervalSince(fetchedAt) < 900 { return }
        }
        let token = UUID()
        request = token
        isLoading = true
        loadingSlots = Set(availableSlots())
        failedSlots = []
        defer {
            if request == token { request = nil; isLoading = false; loadingSlots = [] }
        }
        let slots = availableSlots()
        var server: [Slot: Content] = [:]
        var serverError: String?
        do {
            server = try await fetchHome(force)
        } catch {
            serverError = error.localizedDescription
        }
        guard !Task.isCancelled, request == token, binding == MusicProviderContext.shared.authenticationKey else { return }
        // Make server modules visible before any slower fallback completes.
        for slot in slots {
            if let fresh = server[slot] {
                contents[slot] = fresh
                slotErrors[slot] = nil
                loadingSlots.remove(slot)
            }
        }
        prefetchCovers()
        await withTaskGroup(of: (Slot, Content?, String?).self) { group in
            for slot in slots where server[slot] == nil {
                group.addTask {
                    let result: (Content?, String?)
                    switch slot {
                    case .playlists: result = await self.fallbackPlaylists(needed: true, loggedIn: loggedIn)
                    case .trending: result = await self.fallbackSongs(needed: true)
                    case .regional: result = (await self.fallbackRegional(needed: true), nil)
                    case .newSongs, .radios, .forYou, .hiddenGems: result = (nil, nil)
                    // Bodian lists its modules per account; a module it left out is simply absent.
                    case .personalPlaylists, .treasurePlaylists, .themePlaylists: result = (.playlists([]), nil)
                    case .encounterSongs, .similarSongs: result = (.songs([]), nil)
                    }
                    return (slot, result.0, result.1)
                }
            }
            var failures = Set<Slot>()
            for await (slot, fresh, message) in group {
                guard !Task.isCancelled, request == token,
                      binding == MusicProviderContext.shared.authenticationKey else { continue }
                if let fresh {
                    contents[slot] = fresh
                    slotErrors[slot] = nil
                } else {
                    failures.insert(slot); failedSlots.insert(slot)
                    // Keep any previous content visible; only the failure
                    // copy updates, so one slot cannot blank the page.
                    slotErrors[slot] = message ?? serverError
                }
                loadingSlots.remove(slot)
            }
            guard !Task.isCancelled, request == token,
                  binding == MusicProviderContext.shared.authenticationKey else { return }
            failedSlots = failures
        }
        guard !Task.isCancelled, request == token, binding == MusicProviderContext.shared.authenticationKey else { return }
        prefetchCovers()
        fetchedAt = now
    }

    /// Warm the cover cache for the playlist shelves that just loaded, so
    /// the cards show pixels instead of placeholders when they scroll into
    /// view — and still show them after a tab re-entry recreates the rows.
    private func prefetchCovers() {
        var urls: [URL] = []
        for content in contents.values {
            guard case .playlists(let playlists) = content else { continue }
            urls += playlists.prefix(24).compactMap { $0.coverURL?.resizedImageURL(1024) }
        }
        guard !urls.isEmpty else { return }
        Task { await ImageCache.shared.prefetch(urls: urls) }
    }

    /// Retry one failed shelf only; the rest of the page is untouched.
    func retry(slot: Slot, loggedIn: Bool) async {
        guard !loadingSlots.contains(slot) else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        loadingSlots.insert(slot)
        defer { loadingSlots.remove(slot) }
        let result: (Content?, String?)
        switch slot {
        case .playlists: result = await fallbackPlaylists(needed: true, loggedIn: loggedIn)
        case .trending: result = await fallbackSongs(needed: true)
        default:
            await load(loggedIn: loggedIn, force: true)
            return
        }
        guard !Task.isCancelled, binding == MusicProviderContext.shared.authenticationKey else { return }
        if let fresh = result.0 {
            contents[slot] = fresh
            failedSlots.remove(slot)
            slotErrors[slot] = nil
            prefetchCovers()
        } else {
            failedSlots.insert(slot)
            slotErrors[slot] = result.1
        }
    }

    private func fallbackPlaylists(needed: Bool, loggedIn: Bool) async -> (Content?, String?) {
        guard needed else { return (nil, nil) }
        do {
            return (.playlists(try await fetchPlaylists(loggedIn)), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func fallbackSongs(needed: Bool) async -> (Content?, String?) {
        guard needed else { return (nil, nil) }
        do {
            let songs = try await fetchSongs(0)
            return (.songs(Self.mergeSongs([songs], limit: 100)), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    private func fallbackRegional(needed: Bool) async -> Content? {
        guard needed else { return nil }
        let fetch = fetchSongs
        return await withTaskGroup(of: (Int, [Track]?).self) { group in
            for (index, area) in [7, 96, 8, 16].enumerated() {
                group.addTask { (index, try? await fetch(area)) }
            }
            var batches: [Int: [Track]] = [:]
            for await (index, songs) in group { if let songs { batches[index] = songs } }
            guard !batches.isEmpty else { return nil }
            return .songs(Self.mergeSongs((0..<4).compactMap { batches[$0] }, limit: 100))
        }
    }

    /// Interleave regions so a full first page represents every available region.
    static func mergeSongs(_ groups: [[Track]], limit: Int) -> [Track] {
        HomeSongSuggestionSelection.select(groups, excluding: [], limit: limit)
    }
}
