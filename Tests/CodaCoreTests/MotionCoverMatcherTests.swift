import Testing
@testable import CodaCore

/// Official dynamic covers respect the official release: matching is
/// cover-first, and the text fallback must keep versions apart. The
/// original "Speak Now" must never borrow the Taylor's Version
/// artwork, and vice versa.
@Suite struct MotionCoverMatcherTests {

    @Test func originalRejectsTaylorsVersion() {
        #expect(MotionCoverMatcher.variantMismatch(
            candidateTitle: "Speak Now (Taylor's Version)",
            candidateAlbum: "Speak Now (Taylor's Version)",
            ownTitle: "Speak Now", ownAlbum: "Speak Now"))
    }

    @Test func taylorsVersionAcceptsTaylorsVersion() {
        #expect(!MotionCoverMatcher.variantMismatch(
            candidateTitle: "Speak Now (Taylor's Version)",
            candidateAlbum: "Speak Now (Taylor's Version)",
            ownTitle: "Speak Now", ownAlbum: "Speak Now (Taylor's Version)"))
    }

    @Test func taylorsVersionRejectsOriginal() {
        #expect(MotionCoverMatcher.variantMismatch(
            candidateTitle: "Speak Now", candidateAlbum: "Speak Now",
            ownTitle: "Speak Now (Taylor's Version)",
            ownAlbum: "Speak Now (Taylor's Version)"))
    }

    @Test func variantMarkersBothWays() {
        #expect(MotionCoverMatcher.variantMismatch(
            candidateTitle: "嘉宾 (粤语版)", candidateAlbum: "嘉宾 (粤语版)",
            ownTitle: "嘉宾", ownAlbum: "嘉宾"))
        #expect(!MotionCoverMatcher.variantMismatch(
            candidateTitle: "嘉宾 (粤语版)", candidateAlbum: "嘉宾 (粤语版)",
            ownTitle: "嘉宾 (粤语版)", ownAlbum: "嘉宾 (粤语版)"))
        #expect(MotionCoverMatcher.variantMismatch(
            candidateTitle: "Song (Remix)", candidateAlbum: "Song - Single",
            ownTitle: "Song", ownAlbum: "Song"))
        #expect(MotionCoverMatcher.variantMismatch(
            candidateTitle: "Song (Live)", candidateAlbum: "Live Album",
            ownTitle: "Song", ownAlbum: "Studio Album"))
        #expect(!MotionCoverMatcher.variantMismatch(
            candidateTitle: "Song", candidateAlbum: "Album",
            ownTitle: "Song", ownAlbum: "Album"))
    }

    @Test func sameReleaseKeepsVersionsApart() {
        #expect(!MotionCoverMatcher.sameRelease(
            "Speak Now (Taylor's Version)", "Speak Now"))
        #expect(MotionCoverMatcher.sameRelease(
            "Speak Now (Taylor's Version)", "Speak Now (Taylor's Version)"))
    }

    /// Synthetic 9x8 covers: the same picture re-served (slight
    /// brightness shift) stays within the same-cover distance, a
    /// different composition (original vs re-recording cover) does
    /// not.
    @Test func coverFingerprintSeparatesEditions() throws {
        // Original: bright figure left, dark right.
        var original = [UInt8](repeating: 0, count: 72)
        // Re-recording: bright centre band, dark edges.
        var rerecording = [UInt8](repeating: 0, count: 72)
        for row in 0..<8 {
            for column in 0..<9 {
                original[row * 9 + column] = UInt8(240 - column * 25)
                let centre = abs(column - 4)
                rerecording[row * 9 + column] = UInt8(240 - centre * 50)
            }
        }
        let originalHash = try #require(CoverFingerprint.hash(gray9x8: original))
        let rerecordingHash = try #require(CoverFingerprint.hash(gray9x8: rerecording))
        #expect(!CoverFingerprint.isSameCover(originalHash, rerecordingHash))

        // Same cover, uniformly darker re-encode: identical dHash.
        let darker = original.map { UInt8(max(0, Int($0) - 30)) }
        let darkerHash = try #require(CoverFingerprint.hash(gray9x8: darker))
        #expect(CoverFingerprint.isSameCover(originalHash, darkerHash))
        #expect(CoverFingerprint.distance(originalHash, darkerHash) == 0)
    }

    @Test func sameImageAddressIgnoresSizing() throws {
        let small = try #require(URL(string:
            "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/ab/cd/300x300bb.jpg"))
        let large = try #require(URL(string:
            "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/ab/cd/1200x1200bb.jpg"))
        let other = try #require(URL(string:
            "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/ef/gh/300x300bb.jpg"))
        #expect(CoverFingerprint.sameImageAddress(small, large))
        #expect(!CoverFingerprint.sameImageAddress(small, other))
    }
}
