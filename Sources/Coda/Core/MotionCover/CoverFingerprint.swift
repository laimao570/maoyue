import Foundation
import ImageIO
import CoreGraphics

/// Perceptual fingerprint of an album cover, for deciding whether a
/// candidate official dynamic cover belongs to the same release as the
/// playing track.
///
/// Matching by title alone cross-matches re-recordings: the original
/// "Speak Now" and "Speak Now (Taylor's Version)" share a song title
/// and near-identical durations, but their covers are different
/// pictures. The cover is the release's identity, so candidates are
/// gated on it first; after a text match the hash must agree, and
/// an unverifiable cover rejects the candidate (see `recheckAgrees`).
///
/// dHash: shrink to 9x8 grayscale, one bit per horizontal neighbour
/// comparison. The same cover served by different platforms (different
/// size, compression, CDN) lands within a few bits; a different
/// edition's cover lands far away.
enum CoverFingerprint {
    /// Hamming distance at or below which two covers are the same
    /// picture. Same-cover cross-platform copies measure 0-6 in
    /// practice; different editions measure well above this.
    static let sameCoverDistance = 10

    static func hash(imageData: Data) -> UInt64? {
        guard let source = CGImageSourceCreateWithData(
            imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
              ] as CFDictionary) else { return nil }
        return hash(image: thumbnail)
    }

    static func hash(image: CGImage) -> UInt64? {
        let width = 9, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return hash(gray9x8: pixels)
    }

    /// One bit per pixel pair: brighter than its right neighbour.
    static func hash(gray9x8 pixels: [UInt8]) -> UInt64? {
        guard pixels.count == 72 else { return nil }
        var value: UInt64 = 0
        for row in 0..<8 {
            for column in 0..<8 {
                value <<= 1
                if pixels[row * 9 + column] > pixels[row * 9 + column + 1] {
                    value |= 1
                }
            }
        }
        return value
    }

    static func distance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    static func isSameCover(_ lhs: UInt64, _ rhs: UInt64) -> Bool {
        distance(lhs, rhs) <= sameCoverDistance
    }

    /// Hash re-check after a text match. Text alone cross-matches
    /// re-recordings, so when both covers exist the hash must
    /// actually agree: a cover that cannot be fetched or hashed is
    /// unverifiable and rejects the candidate (callers retry the
    /// fetch once first). Only when one side has no cover at all is
    /// there nothing to re-check, and the strict text result stands.
    static func recheckAgrees(
        ownCoverPresent: Bool,
        candidateCoverPresent: Bool,
        ownHash: UInt64?,
        candidateHash: UInt64?
    ) -> Bool {
        guard ownCoverPresent, candidateCoverPresent else { return true }
        guard let ownHash, let candidateHash else { return false }
        return isSameCover(ownHash, candidateHash)
    }

    /// The same image address modulo CDN sizing parameters
    /// (`?param=300y300`, `300x300bb.jpg` size tokens): identical
    /// addresses are the same cover without downloading anything.
    static func sameImageAddress(_ lhs: URL, _ rhs: URL) -> Bool {
        imageAddressKey(lhs) == imageAddressKey(rhs)
    }

    private static func imageAddressKey(_ url: URL) -> String {
        var path = url.path.lowercased()
        // Apple mzstatic size token: ".../300x300bb.jpg" vs "1200x1200bb.jpg".
        path = path.replacingOccurrences(
            of: #"/\d+x\d+[a-z]*\.(jpg|png|webp)$"#,
            with: "/cover.$1", options: .regularExpression)
        // QQ size token: "T002R300x300M000<mid>.jpg".
        path = path.replacingOccurrences(
            of: #"r\d+x\d+"#, with: "r", options: .regularExpression)
        return (url.host?.lowercased() ?? "") + path
    }
}
