#if os(iOS)
import UIKit

/// JPEG-encode an image, scaled to at most `maxEdge` px.
/// The NetEase upload API only takes square JPEGs, so the crop view hands
/// over a free rectangle and this step center-crops it to square before
/// encoding — that is the normal step, not a fallback. Shared by the
/// avatar and playlist-cover editors.
enum SquarePhotoJPEG {
    /// Returns the JPEG data and its pixel edge, or `(nil, 0)` when the
    /// image has no size. The input is the free crop rectangle; it is
    /// center-cropped to square here because the upload API requires it.
    static func jpeg(_ image: UIImage, maxEdge: Int) -> (Data?, Int) {
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return (nil, 0) }
        let target = max(1, Int((side * min(1, CGFloat(maxEdge) / side)).rounded()))
        let scale = CGFloat(target) / side
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: target, height: target), format: format)
        let cropped = renderer.image { _ in
            let drawSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let origin = CGPoint(x: -((image.size.width - side) / 2) * scale,
                                 y: -((image.size.height - side) / 2) * scale)
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
        return (cropped.jpegData(compressionQuality: 0.9), target)
    }
}
#endif
