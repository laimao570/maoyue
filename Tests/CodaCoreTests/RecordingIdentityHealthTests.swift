import Foundation
import Testing
@testable import CodaCore

@Suite("Recording identity, playlist health, account notice")
struct RecordingIdentityHealthTests {
    private func track(id: Int, name: String, artist: String, album: String,
                       durationMS: Int, cover: String? = "https://example.com/c.jpg",
                       fee: Int = 0, noCopyright: Bool = false) -> Track {
        Track(id: id, name: name, platformSong: nil,
              artists: [ArtistRef(id: 1, name: artist)],
              album: AlbumRef(id: 2, name: album, picUrl: cover),
              durationMS: durationMS, alias: [], transNames: [],
              fee: fee, mvID: 0, trackNo: 0, disc: nil,
              noCopyright: noCopyright, isCloud: false, embeddedPrivilege: nil)
    }

    @Test func sameRecordingMergesOnlyWhenEverythingAgrees() {
        let studio = track(id: 1, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)
        let edition = track(id: 2, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 270_500)
        #expect(RecordingIdentity.isSameRecording(studio, edition))
        // Album mismatch, artist mismatch and duration drift refuse.
        #expect(!RecordingIdentity.isSameRecording(
            studio, track(id: 3, name: "晴天", artist: "周杰伦", album: "精选集", durationMS: 269_000)))
        #expect(!RecordingIdentity.isSameRecording(
            studio, track(id: 4, name: "晴天", artist: "翻唱歌手", album: "叶惠美", durationMS: 269_000)))
        #expect(!RecordingIdentity.isSameRecording(
            studio, track(id: 5, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 275_000)))
        #expect(!RecordingIdentity.isSameRecording(
            studio, track(id: 6, name: "晴天", artist: "周杰伦", album: "", durationMS: 269_000)))
    }

    @Test func variantsNeverMergeIntoStudioRow() {
        let studio = track(id: 1, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)
        let live = track(id: 2, name: "晴天 (Live)", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)
        let inst = track(id: 3, name: "晴天", artist: "周杰伦", album: "叶惠美 (伴奏版)", durationMS: 269_000)
        let cover = track(id: 4, name: "晴天 (翻唱)", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)
        #expect(!RecordingIdentity.isSameRecording(studio, live))
        #expect(!RecordingIdentity.isSameRecording(studio, inst))
        #expect(!RecordingIdentity.isSameRecording(studio, cover))
        #expect(RecordingIdentity.variantLabel(of: live) == "现场版")
        #expect(RecordingIdentity.variantLabel(of: inst) == "伴奏版")
        #expect(RecordingIdentity.variantLabel(of: cover) == "翻唱版")
        #expect(RecordingIdentity.variantLabel(of: studio) == nil)
        let groups = RecordingIdentity.group([studio, live, inst])
        #expect(groups.count == 3)
    }

    @Test func strictReplacementRejectsLiveInstrumentalAndDrift() {
        let broken = track(id: 1, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)
        #expect(RecordingIdentity.isStrictReplacement(
            original: broken,
            candidate: track(id: 2, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 270_000)))
        #expect(!RecordingIdentity.isStrictReplacement(
            original: broken,
            candidate: track(id: 3, name: "晴天 (Live)", artist: "周杰伦", album: "叶惠美", durationMS: 269_000)))
        #expect(!RecordingIdentity.isStrictReplacement(
            original: broken,
            candidate: track(id: 4, name: "晴天", artist: "周杰伦", album: "伴奏版", durationMS: 269_000)))
        #expect(!RecordingIdentity.isStrictReplacement(
            original: broken,
            candidate: track(id: 5, name: "晴天", artist: "周杰伦", album: "叶惠美", durationMS: 272_000)))
        #expect(!RecordingIdentity.isStrictReplacement(
            original: broken,
            candidate: track(id: 6, name: "晴天", artist: "别人", album: "叶惠美", durationMS: 269_000)))
    }

    @Test func healthScanClassifiesAndScores() {
        let good = track(id: 1, name: "甲", artist: "歌手", album: "专辑", durationMS: 200_000)
        let duplicate = track(id: 1, name: "甲", artist: "歌手", album: "专辑", durationMS: 200_000)
        let gone = track(id: 2, name: "乙", artist: "歌手", album: "专辑", durationMS: 200_000,
                         noCopyright: true)
        let vip = track(id: 3, name: "丙", artist: "歌手", album: "专辑", durationMS: 200_000,
                        fee: 1)
        let noCover = track(id: 4, name: "丁", artist: "歌手", album: "专辑", durationMS: 200_000,
                            cover: nil)
        let live = track(id: 5, name: "戊 (Live)", artist: "歌手", album: "专辑", durationMS: 200_000)
        let report = PlaylistHealth.scan(
            tracks: [good, duplicate, gone, vip, noCover, live],
            privileges: [:], isLoggedIn: true, vipType: 0,
            membershipIsMember: nil)
        #expect(report.issues(of: .duplicateExact).count == 1)
        #expect(report.issues(of: .unplayable).count == 1)
        #expect(report.issues(of: .trialRestricted).count == 1)
        #expect(report.issues(of: .missingCover).count == 1)
        #expect(report.issues(of: .liveMixed).count == 1)
        // 100 - 2 (duplicate) - 4 (unplayable) - 2 (trial) - 1 - 1
        #expect(report.score == 90)
        #expect(PlaylistHealth.scan(tracks: [], privileges: [:], isLoggedIn: false,
                                    vipType: 0, membershipIsMember: nil).score == nil)
    }

    @Test func liveAlbumIsNotMixedAndMemberIsNotTrialRestricted() {
        let liveA = track(id: 1, name: "甲 (Live)", artist: "歌手", album: "现场", durationMS: 200_000)
        let liveB = track(id: 2, name: "乙 (Live)", artist: "歌手", album: "现场", durationMS: 200_000)
        let report = PlaylistHealth.scan(tracks: [liveA, liveB], privileges: [:],
                                         isLoggedIn: true, vipType: 110,
                                         membershipIsMember: true)
        #expect(report.issues(of: .liveMixed).isEmpty)
        let vip = track(id: 3, name: "丙", artist: "歌手", album: "专辑", durationMS: 200_000, fee: 1)
        let memberReport = PlaylistHealth.scan(tracks: [vip], privileges: [:],
                                               isLoggedIn: true, vipType: 110,
                                               membershipIsMember: true)
        #expect(memberReport.issues(of: .trialRestricted).isEmpty)
    }

    @Test func accountNoticeStatesInvalidAndStaleHonestly() {
        #expect(MusicAccountManager.accountNotice(
            validity: .invalid, lastVerifiedAt: Date())?.contains("已失效") == true)
        let stale = MusicAccountManager.accountNotice(
            validity: .valid,
            lastVerifiedAt: Date(timeIntervalSinceNow: -8 * 24 * 3600))
        #expect(stale?.contains("未验证") == true)
        #expect(stale?.contains("到期") != true)
        #expect(MusicAccountManager.accountNotice(
            validity: .valid, lastVerifiedAt: Date()) == nil)
        #expect(MusicAccountManager.accountNotice(
            validity: .unknown, lastVerifiedAt: nil) != nil)
    }
}
