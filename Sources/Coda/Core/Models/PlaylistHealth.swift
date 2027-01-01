import Foundation

/// Playlist health scan (1.5.2 item 5): duplicates, delisted /
/// unplayable, trial-restricted, missing covers and live cuts mixed
/// into a studio playlist, plus a transparent health score.
///
/// Only facts already in the loaded playlist are judged. Trial
/// restriction is read from NetEase privilege/fee data (or a known
/// non-member account facing a paid platform track); no stream URL is
/// probed per song, so the wording stays 可能只能试听. A missing cover
/// means the track's own fields carry none — list rows may still
/// complete one from another platform at display time.
enum PlaylistHealth {
    enum IssueKind: String, CaseIterable, Identifiable {
        case duplicateExact = "重复歌曲"
        case duplicateRecording = "疑似重复版本"
        case unplayable = "下架或不可播"
        case trialRestricted = "可能只能试听"
        case missingCover = "缺封面"
        case liveMixed = "现场版混入"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .duplicateExact: return "doc.on.doc"
            case .duplicateRecording: return "square.on.square"
            case .unplayable: return "nosign"
            case .trialRestricted: return "timer"
            case .missingCover: return "photo"
            case .liveMixed: return "mic"
            }
        }

        /// Health-score deduction per issue. Kept small and visible so
        /// the score can be explained in one line under the result.
        var deduction: Int {
            switch self {
            case .unplayable: return 4
            case .trialRestricted, .duplicateExact: return 2
            case .duplicateRecording, .missingCover, .liveMixed: return 1
            }
        }
    }

    struct Issue: Identifiable {
        let kind: IssueKind
        /// Position in the playlist's own order (0-based).
        let index: Int
        let track: Track
        let detail: String
        var id: String { "\(kind.rawValue):\(index):\(track.playbackIdentityKey)" }
    }

    struct Report {
        let trackCount: Int
        let issues: [Issue]
        /// 100 minus per-issue deductions, floored at 0. Nil for an
        /// empty playlist, where a score would be invented.
        let score: Int?

        func issues(of kind: IssueKind) -> [Issue] { issues.filter { $0.kind == kind } }
        var isHealthy: Bool { issues.isEmpty }
    }

    /// - Parameter membershipIsMember: the active account's membership
    ///   on this playlist's platform when known; nil when unknown, in
    ///   which case paid platform tracks are not judged at all.
    static func scan(tracks: [Track],
                     privileges: [Int: TrackPrivilege],
                     isLoggedIn: Bool,
                     vipType: Int,
                     membershipIsMember: Bool?) -> Report {
        var issues: [Issue] = []

        var firstIndexByIdentity: [String: Int] = [:]
        for (index, track) in tracks.enumerated() {
            let identity = track.playbackIdentityKey
            if let first = firstIndexByIdentity[identity] {
                issues.append(Issue(kind: .duplicateExact, index: index, track: track,
                                    detail: "与第 \(first + 1) 首是同一首歌"))
            } else {
                firstIndexByIdentity[identity] = index
            }
        }
        // Same recording under a different edition/id: worth a look,
        // never auto-removed — the user may keep both on purpose.
        let groups = RecordingIdentity.group(tracks)
        for group in groups where group.versions.count > 1 {
            for version in group.versions.dropFirst() {
                guard let index = tracks.firstIndex(where: {
                    $0.playbackIdentityKey == version.playbackIdentityKey
                }), !issues.contains(where: { $0.kind == .duplicateExact && $0.index == index })
                else { continue }
                issues.append(Issue(kind: .duplicateRecording, index: index, track: version,
                                    detail: "与歌单里另一首同名同歌手同时长，疑似同一录音的另一版本"))
            }
        }

        let liveCount = tracks.filter { RecordingIdentity.isLive($0) }.count
        // A live album is not "mixed"; flag live cuts only when they
        // are a minority inside a mostly-studio playlist.
        let liveIsMixed = liveCount > 0 && liveCount * 2 < tracks.count

        for (index, track) in tracks.enumerated() {
            if track.platformSong == nil, !track.isLocalSourceTrack {
                let playability = track.playability(privilege: privileges[track.id],
                                                    isLoggedIn: isLoggedIn, vipType: vipType)
                switch playability {
                case .delisted, .noCopyright:
                    issues.append(Issue(kind: .unplayable, index: index, track: track,
                                        detail: "平台标记为\(playability.reason ?? "不可播")"))
                case .vipOnly, .paidAlbum:
                    issues.append(Issue(kind: .trialRestricted, index: index, track: track,
                                        detail: "\(playability.reason ?? "付费")，当前账号可能只能试听片段"))
                case .playable:
                    break
                }
            } else if let song = track.platformSong, song.fee != 0,
                      membershipIsMember == false {
                issues.append(Issue(kind: .trialRestricted, index: index, track: track,
                                    detail: "付费/VIP 歌曲，当前账号非会员，可能只能试听片段"))
            }
            if CoverFallbackResolver.ownCoverURLString(track) == nil {
                issues.append(Issue(kind: .missingCover, index: index, track: track,
                                    detail: "歌曲自带封面为空，列表里可能靠其他平台补图"))
            }
            if liveIsMixed, RecordingIdentity.isLive(track) {
                issues.append(Issue(kind: .liveMixed, index: index, track: track,
                                    detail: "现场版混在以录音室版为主的歌单里"))
            }
        }

        issues.sort { ($0.index, $0.kind.rawValue) < ($1.index, $1.kind.rawValue) }
        let score: Int? = tracks.isEmpty ? nil
            : max(0, 100 - issues.reduce(0) { $0 + $1.kind.deduction })
        return Report(trackCount: tracks.count, issues: issues, score: score)
    }
}
