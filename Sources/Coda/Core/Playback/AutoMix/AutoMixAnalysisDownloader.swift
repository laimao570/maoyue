// SPDX-License-Identifier: GPL-3.0-only
// On-demand whole-song download for smart-mix analysis, adapted from
// MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
//
// MeloX's chain: the coordinator resolves a PlaybackSource (downloaded
// file first, else the network URL from NeteaseAPI.playbackSource), and
// its analyzer stages a non-file URL by downloading the WHOLE song with
// URLSession.shared.download into a per-analyzer tmp dir
// (<beatAnalysisDirectoryPrefix><UUID>), named
// <songID>-<UUID>.<ext>, keeping at most 3 staged files (FIFO eviction).
// It first tries to decode the remote URL directly with AVAssetReader
// and only stages on failure; there is no Wi-Fi/cellular gate — the
// "分析网络歌曲" switch is the only opt-in (default on, same as here).
//
// Heartbeat's ported analyzer only accepts local file URLs, so the
// streaming-decode attempt is gone: the delegate downloads the whole
// song through this downloader whenever the cached copy is missing and
// the switch is on. The take-chain is Heartbeat's own — the playback
// resolve ladder (resolveCrossfadeAsset: AudioCache, then official
// NeteaseAPI.preferredSongURL, then UnblockResolver custom sources) at
// preferredPlaybackQuality — while the staging (whole-file download,
// tmp dir, max 3 files) mirrors MeloX.
//
// Two deliberate differences from MeloX:
// - The staged filename is deterministic per track (<trackID>.<ext>)
//   instead of <trackID>-<UUID>.<ext>: Heartbeat's analyzer caches
//   analyses by file URL, so a stable path lets a re-plan hit the
//   in-memory analysis cache instead of re-downloading AND re-analyzing
//   (e.g. when the playlist loops). The bytes are the same song, so a
//   re-downloaded file at the same path is still a valid cache key.
// - Nothing is ever promoted into AudioCache: the delegate has no
//   "analysis finished" hook, so a cache lease committed for analysis
//   could not be released at the right time, and the write would race
//   playback's own progressive cache writer for the same track. The
//   incoming song still ends up cached the normal way — playback's
//   resource loader streams it into AudioCache while it plays — so the
//   analysis download costs one extra fetch of one song, exactly like
//   MeloX (which never promotes staged files into its DownloadStore).

import Foundation

/// Whole-song downloads staged in tmp for the analyzer. One instance
/// lives on the player; the staging directory is per-instance (UUID
/// suffix) and holds at most `maximumStagedFiles` files.
actor AutoMixAnalysisDownloader {
    /// MeloX's cap: staged files beyond this are evicted oldest-first.
    static let maximumStagedFiles = 3

    private var stagingDirectory: URL?
    private var stagedURLs: [Int: URL] = [:]
    private var stagedOrder: [Int] = []

    /// Download the whole song at `remoteURL` into the staging dir and
    /// return the staged file URL, or a still-present staged copy from
    /// an earlier pair. Throws on download/HTTP/file errors and on
    /// cancellation — the caller (the AutoMix delegate) turns any throw
    /// into nil so the planner falls back; nothing here ever blocks a
    /// song switch. Concurrent downloads run in parallel (actor
    /// reentrancy); two racing downloads of the same track both land on
    /// the same deterministic path and the loser just uses the winner's
    /// file.
    func stagedFile(
        forTrackID trackID: Int,
        remoteURL: URL
    ) async throws -> URL {
        if let existing = stagedURLs[trackID],
           FileManager.default.fileExists(atPath: existing.path) {
            stagedOrder.removeAll { $0 == trackID }
            stagedOrder.append(trackID)
            return existing
        }

        let (temporaryURL, response) = try await URLSession.shared.download(from: remoteURL)
        try Task.checkCancellation()
        if let httpResponse = response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            throw AutoMixAnalysisDownloadError.invalidRemoteResponse
        }

        let directory = try ensureStagingDirectory()
        // Stage via a unique temp name first, then move onto the
        // deterministic per-track path (atomic enough for the race: the
        // loser finds the winner's file already there and uses it).
        let tempURL = directory.appendingPathComponent(
            UUID().uuidString, isDirectory: false
        ).appendingPathExtension("tmp")
        do {
            try FileManager.default.moveItem(at: temporaryURL, to: tempURL)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        let destination = directory.appendingPathComponent(
            "\(trackID)", isDirectory: false
        )
        let destinationWithExtension: URL
        if let pathExtension = Self.sanitizedExtension(from: remoteURL) {
            destinationWithExtension = destination.appendingPathExtension(pathExtension)
        } else {
            destinationWithExtension = destination
        }
        do {
            try FileManager.default.moveItem(at: tempURL, to: destinationWithExtension)
        } catch {
            // A concurrent download of the same track won the race (or
            // the destination was already staged): use its file rather
            // than deleting it — the analyzer may already be reading it.
            try? FileManager.default.removeItem(at: tempURL)
            guard FileManager.default.fileExists(atPath: destinationWithExtension.path) else {
                throw error
            }
        }
        if let previous = stagedURLs[trackID],
           previous != destinationWithExtension {
            try? FileManager.default.removeItem(at: previous)
        }
        stagedURLs[trackID] = destinationWithExtension
        stagedOrder.removeAll { $0 == trackID }
        stagedOrder.append(trackID)
        while stagedOrder.count > Self.maximumStagedFiles {
            let oldest = stagedOrder.removeFirst()
            if let url = stagedURLs.removeValue(forKey: oldest) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return destinationWithExtension
    }

    /// Drop every staged file and recreate the staging dir. Called when
    /// AutoMix is turned off; the LRU cap above is the bound the rest
    /// of the time (tmp is also purgeable by the OS). Analysis results
    /// already computed stay in the analyzer's in-memory cache.
    func clear() {
        for url in stagedURLs.values {
            try? FileManager.default.removeItem(at: url)
        }
        stagedURLs.removeAll()
        stagedOrder.removeAll()
        if let stagingDirectory {
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
        stagingDirectory = nil
    }

    private func ensureStagingDirectory() throws -> URL {
        if let stagingDirectory,
           FileManager.default.fileExists(atPath: stagingDirectory.path) {
            return stagingDirectory
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "heartbeat-automix-analysis-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        stagingDirectory = directory
        return directory
    }

    /// Keep the extension short and alphanumeric (same rule as
    /// AudioCache's sanitizer); the analyzer sniffs the format, so no
    /// extension at all is fine when the URL has none usable.
    private static func sanitizedExtension(from url: URL) -> String? {
        let raw = url.pathExtension.lowercased()
        guard !raw.isEmpty,
              raw.count <= 10,
              raw.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            return nil
        }
        return raw
    }

    deinit {
        if let stagingDirectory {
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
    }
}

enum AutoMixAnalysisDownloadError: Error {
    case invalidRemoteResponse
}
