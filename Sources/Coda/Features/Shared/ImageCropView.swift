#if os(iOS)
import SwiftUI
import UIKit

/// Full-screen crop with a large preview and a freely resizable
/// crop frame (iOS Photos-style). Drag a corner or edge handle to resize
/// the frame, drag inside the frame to move it, pinch to zoom the image,
/// drag outside the frame to pan the image, double-tap to reset.
/// The frame is free — width and height resize independently, not locked
/// to a square. Confirm returns the cropped rectangle (long side at most
/// 1024 px, no upscaling for small sources); cancel returns nothing.
/// Used by the avatar and playlist-cover editors. (The NetEase upload API
/// only takes square JPEGs, so the caller center-crops the rectangle to
/// square before upload; the avatar/cover display clips it anyway.)
struct ImageCropView: View {
    let image: UIImage
    let onConfirm: (UIImage) -> Void
    let onCancel: () -> Void

    // Image transform.
    @State private var scale: CGFloat = 0
    @State private var offset: CGSize = .zero
    @State private var panTranslation: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1

    // Crop frame (screen coordinates) + live drag state.
    @State private var frameRect: CGRect = .zero
    @State private var frameMove: CGSize? = nil
    @State private var frameResize: (ResizeHandle, CGSize)? = nil

    // Geometry captured from the container.
    @State private var viewSize: CGSize = .zero
    @State private var fitSize: CGSize = .zero
    @State private var topInset: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    // Hardware safe area from the key window. GeometryReader's
    // safeAreaInsets reads ~0 in a full-screen cover (the app window
    // consumes the container safe area), which put the toolbar under
    // the Dynamic Island; the window value is the real one.
    @State private var windowTopInset: CGFloat = 0
    @State private var windowBottomInset: CGFloat = 0

    private let maxScale: CGFloat = 6
    private let outputEdge: CGFloat = 1024
    private let minFrameSide: CGFloat = 60
    private let handleHitSize: CGFloat = 44

    private var committedScale: CGFloat { scale == 0 ? minScale : scale }

    private var minScale: CGFloat { minScaleValue(fit: fitSize, frame: frameRect) }

    // MARK: - Gestures

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .updating($pinch) { value, state, _ in state = value }
            .onEnded { value in
                let next = max(minScale, min(maxScale, committedScale * value))
                scale = next
                offset = clampedOffset(offset, scale: next, fit: fitSize, frame: frameRect, size: viewSize)
                frameRect = clampFrame(frameRect, in: currentFrameBounds())
            }
    }

    /// Pans the image. Attached to the container (not the scaled image) so
    /// the translation is in screen points. Drags that start inside the
    /// crop frame are ignored — those move the frame instead.
    private var imagePanGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                guard !frameRect.contains(value.startLocation) else { return }
                panTranslation = value.translation
            }
            .onEnded { value in
                if !frameRect.contains(value.startLocation) {
                    offset = clampedOffset(CGSize(width: offset.width + value.translation.width, height: offset.height + value.translation.height), scale: committedScale, fit: fitSize, frame: frameRect, size: viewSize)
                }
                panTranslation = .zero
            }
    }

    private var frameMoveGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                guard pinch == 1 else { return }
                frameMove = value.translation
            }
            .onEnded { _ in
                if let move = frameMove {
                    frameRect = clampFrame(frameRect.offsetBy(dx: move.width, dy: move.height), in: currentFrameBounds())
                    frameMove = nil
                    afterFrameChange()
                }
            }
    }

    private func resizeGesture(handle: ResizeHandle) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard pinch == 1 else { return }
                frameResize = (handle, value.translation)
            }
            .onEnded { _ in
                if let resize = frameResize {
                    frameRect = clampFrame(resizedFrame(frameRect, handle: resize.0, translation: resize.1), in: currentFrameBounds())
                    frameResize = nil
                    afterFrameChange()
                }
            }
    }

    /// After the frame moves or resizes, make sure the image still covers it.
    private func afterFrameChange() {
        scale = max(committedScale, minScale)
        offset = clampedOffset(offset, scale: scale, fit: fitSize, frame: frameRect, size: viewSize)
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            // Take the larger of the container inset and the key window's
            // hardware inset — the container value reads ~0 here.
            let top = max(proxy.safeAreaInsets.top, windowTopInset)
            let bottom = max(proxy.safeAreaInsets.bottom, windowBottomInset)
            let fit = aspectFitSize(imageSize: image.size, in: size)
            let rawFrame = liveFrame()
            let minS = minScaleValue(fit: fit, frame: rawFrame)
            let base = scale == 0 ? minS : scale
            let effScale = max(minS, min(maxScale, base * pinch))
            let effOffset = clampedOffset(CGSize(width: offset.width + panTranslation.width, height: offset.height + panTranslation.height), scale: effScale, fit: fit, frame: rawFrame, size: size)
            let bounds = frameBounds(size: size, fit: fit, scale: effScale, offset: effOffset, topInset: top, bottomInset: bottom)
            let frame = clampFrame(rawFrame, in: bounds)

            ZStack {
                Color.black.ignoresSafeArea()
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(effScale)
                    .offset(effOffset)
                CropDimShape(frame: frame)
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                cropFrameOverlay(frame: frame)
                    .allowsHitTesting(false)
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .gesture(frameMoveGesture)
                ForEach(ResizeHandle.allCases, id: \.self) { handle in
                    handleView(handle: handle, frame: frame)
                }
                VStack {
                    HStack {
                        Button("取消") { onCancel() }
                            .foregroundStyle(.white)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        Spacer()
                        Text("裁剪照片")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Spacer()
                        Button("使用") {
                            if let cropped = croppedImage(frame: frame, size: size, fit: fit, scale: effScale, offset: effOffset) {
                                onConfirm(cropped)
                            }
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, top + 8)
                    Spacer()
                    Text("拖动边框调整裁剪范围 · 双指缩放 · 双击还原")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.bottom, bottom + 16)
                        .allowsHitTesting(false)
                }
            }
            .gesture(imagePanGesture)
            .simultaneousGesture(pinchGesture)
            .simultaneousGesture(TapGesture(count: 2).onEnded { _ in
                withAnimation(.easeInOut(duration: 0.25)) {
                    frameRect = initialFrame(size: size, topInset: top, bottomInset: bottom)
                    scale = minScaleValue(fit: fit, frame: frameRect)
                    offset = .zero
                }
            })
            .onAppear {
                refreshWindowInsets()
                updateGeometry(size: size, fit: fit, topInset: top, bottomInset: bottom)
            }
            .onChange(of: proxy.size) { newSize in
                let newFit = aspectFitSize(imageSize: image.size, in: newSize)
                refreshWindowInsets()
                updateGeometry(size: newSize, fit: newFit, topInset: top, bottomInset: bottom, reset: true)
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    // MARK: - Frame state

    /// The frame including any in-progress move/resize drag.
    private func liveFrame() -> CGRect {
        var f = frameRect
        if let move = frameMove { f = f.offsetBy(dx: move.width, dy: move.height) }
        if let resize = frameResize { f = resizedFrame(f, handle: resize.0, translation: resize.1) }
        return f
    }

    private func updateGeometry(size: CGSize, fit: CGSize, topInset: CGFloat, bottomInset: CGFloat, reset: Bool = false) {
        viewSize = size
        fitSize = fit
        self.topInset = topInset
        self.bottomInset = bottomInset
        if frameRect == .zero || reset {
            frameRect = initialFrame(size: size, topInset: topInset, bottomInset: bottomInset)
            scale = minScaleValue(fit: fit, frame: frameRect)
            offset = .zero
        }
    }

    /// Reads the hardware safe area from the key window (same pattern as
    /// IMusicPlayerPage.keyWindow). GeometryReader's container inset reads
    /// ~0 in this full-screen cover, so the window value is what places
    /// the toolbar below the Dynamic Island.
    private func refreshWindowInsets() {
        guard let window = Self.keyWindow else { return }
        let insets = window.safeAreaInsets
        if insets.top != windowTopInset { windowTopInset = insets.top }
        if insets.bottom != windowBottomInset { windowBottomInset = insets.bottom }
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    /// Free 3:4 starting rectangle, centered, fitting the usable area.
    private func initialFrame(size: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> CGRect {
        let maxWidth = size.width - 48
        let maxHeight = size.height - topInset - bottomInset - 120
        let height = max(1, min(maxHeight, maxWidth * 4 / 3))
        let width = height * 3 / 4
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    // MARK: - Frame geometry

    /// Resizes the frame freely from one handle: corners change width and
    /// height together, edges change one direction only. The opposite
    /// corner/edge stays anchored. Width and height are independent —
    /// nothing here locks the frame to a square.
    private func resizedFrame(_ frame: CGRect, handle: ResizeHandle, translation: CGSize) -> CGRect {
        // Fixed anchor per handle: the opposite corner/edge.
        let anchorX = (handle == .topLeft || handle == .bottomLeft || handle == .left) ? frame.maxX : frame.minX
        let anchorY = (handle == .topLeft || handle == .topRight || handle == .top) ? frame.maxY : frame.minY
        var minX = frame.minX, maxX = frame.maxX, minY = frame.minY, maxY = frame.maxY
        switch handle {
        case .topLeft:
            minX += translation.width; minY += translation.height
        case .topRight:
            maxX += translation.width; minY += translation.height
        case .bottomLeft:
            minX += translation.width; maxY += translation.height
        case .bottomRight:
            maxX += translation.width; maxY += translation.height
        case .left:
            minX += translation.width
        case .right:
            maxX += translation.width
        case .top:
            minY += translation.height
        case .bottom:
            maxY += translation.height
        }
        // Clamp each side independently (loose cap; the final clampFrame
        // into the image bounds does the real constraining), then
        // re-anchor on the fixed corner/edge.
        let cap = max(viewSize.width, viewSize.height)
        let width = min(max(maxX - minX, minFrameSide), max(cap, minFrameSide))
        let height = min(max(maxY - minY, minFrameSide), max(cap, minFrameSide))
        let originX = (handle == .topLeft || handle == .bottomLeft || handle == .left) ? anchorX - width : anchorX
        let originY = (handle == .topLeft || handle == .topRight || handle == .top) ? anchorY - height : anchorY
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    /// Keeps the frame inside `bounds`, clamping width and height
    /// independently (no square lock).
    private func clampFrame(_ frame: CGRect, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return frame }
        let width = min(max(frame.width, minFrameSide), bounds.width)
        let height = min(max(frame.height, minFrameSide), bounds.height)
        let x = min(max(frame.origin.x, bounds.minX), bounds.maxX - width)
        let y = min(max(frame.origin.y, bounds.minY), bounds.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func currentFrameBounds() -> CGRect {
        frameBounds(size: viewSize, fit: fitSize, scale: committedScale, offset: offset, topInset: topInset, bottomInset: bottomInset)
    }

    private func frameBounds(size: CGSize, fit: CGSize, scale: CGFloat, offset: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> CGRect {
        imageRect(size: size, fit: fit, scale: scale, offset: offset)
            .intersection(usableArea(size: size, topInset: topInset, bottomInset: bottomInset))
    }

    private func imageRect(size: CGSize, fit: CGSize, scale: CGFloat, offset: CGSize) -> CGRect {
        let w = fit.width * scale, h = fit.height * scale
        return CGRect(x: size.width / 2 + offset.width - w / 2,
                      y: size.height / 2 + offset.height - h / 2,
                      width: w, height: h)
    }

    private func usableArea(size: CGSize, topInset: CGFloat, bottomInset: CGFloat) -> CGRect {
        let top = topInset + 56
        let bottom = size.height - bottomInset - 56
        guard bottom - top > 0 else { return CGRect(origin: .zero, size: size) }
        return CGRect(x: 0, y: top, width: size.width, height: bottom - top)
    }

    // MARK: - Image geometry

    private func aspectFitSize(imageSize: CGSize, in area: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let s = min(area.width / imageSize.width, area.height / imageSize.height)
        return CGSize(width: imageSize.width * s, height: imageSize.height * s)
    }

    private func minScaleValue(fit: CGSize, frame: CGRect) -> CGFloat {
        guard fit.width > 0, fit.height > 0, frame.width > 0 else { return 1 }
        return max(1, frame.width / fit.width, frame.height / fit.height)
    }

    /// Clamps the image offset so the displayed image always covers `frame`.
    private func clampedOffset(_ value: CGSize, scale: CGFloat, fit: CGSize, frame: CGRect, size: CGSize) -> CGSize {
        guard scale > 0, fit.width > 0, fit.height > 0, frame.width > 0, size.width > 0, size.height > 0 else { return .zero }
        let halfW = fit.width * scale / 2
        let halfH = fit.height * scale / 2
        let cx = size.width / 2, cy = size.height / 2
        let loX = frame.maxX - cx - halfW
        let hiX = frame.minX - cx + halfW
        let loY = frame.maxY - cy - halfH
        let hiY = frame.minY - cy + halfH
        let x = loX <= hiX ? min(hiX, max(loX, value.width)) : (loX + hiX) / 2
        let y = loY <= hiY ? min(hiY, max(loY, value.height)) : (loY + hiY) / 2
        return CGSize(width: x, height: y)
    }

    // MARK: - Frame overlay

    private func cropFrameOverlay(frame: CGRect) -> some View {
        ZStack {
            Rectangle()
                .stroke(Color.white.opacity(0.9), lineWidth: 1.5)
            Path { p in
                let x1 = frame.width / 3, x2 = frame.width * 2 / 3
                let y1 = frame.height / 3, y2 = frame.height * 2 / 3
                p.move(to: CGPoint(x: x1, y: 0)); p.addLine(to: CGPoint(x: x1, y: frame.height))
                p.move(to: CGPoint(x: x2, y: 0)); p.addLine(to: CGPoint(x: x2, y: frame.height))
                p.move(to: CGPoint(x: 0, y: y1)); p.addLine(to: CGPoint(x: frame.width, y: y1))
                p.move(to: CGPoint(x: 0, y: y2)); p.addLine(to: CGPoint(x: frame.width, y: y2))
            }
            .stroke(Color.white.opacity(0.5), lineWidth: 0.75)
        }
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
    }

    private func handlePoint(_ handle: ResizeHandle, frame: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: frame.minX, y: frame.minY)
        case .topRight: return CGPoint(x: frame.maxX, y: frame.minY)
        case .bottomLeft: return CGPoint(x: frame.minX, y: frame.maxY)
        case .bottomRight: return CGPoint(x: frame.maxX, y: frame.maxY)
        case .top: return CGPoint(x: frame.midX, y: frame.minY)
        case .bottom: return CGPoint(x: frame.midX, y: frame.maxY)
        case .left: return CGPoint(x: frame.minX, y: frame.midY)
        case .right: return CGPoint(x: frame.maxX, y: frame.midY)
        }
    }

    private func handleView(handle: ResizeHandle, frame: CGRect) -> some View {
        ZStack {
            Color.clear
            if handle.isCorner {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.4), radius: 1)
            } else {
                Capsule()
                    .fill(Color.white)
                    .frame(width: handle.isHorizontalEdge ? 22 : 7,
                           height: handle.isHorizontalEdge ? 7 : 22)
                    .shadow(color: .black.opacity(0.4), radius: 1)
            }
        }
        .frame(width: handleHitSize, height: handleHitSize)
        .position(handlePoint(handle, frame: frame))
        .gesture(resizeGesture(handle: handle))
    }

    // MARK: - Render

    /// Maps the on-screen crop frame back to image coordinates and renders
    /// it at up to `outputEdge` px on its long side (no upscaling for small
    /// sources). The framed rectangle is rendered as-is — free crop, not
    /// forced square.
    private func croppedImage(frame: CGRect, size: CGSize, fit: CGSize, scale: CGFloat, offset: CGSize) -> UIImage? {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0, fit.width > 0, fit.height > 0, scale > 0, frame.width > 0, frame.height > 0 else { return nil }
        func toImage(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: ((p.x - offset.width - size.width / 2) / scale + fit.width / 2) / fit.width * w,
                y: ((p.y - offset.height - size.height / 2) / scale + fit.height / 2) / fit.height * h
            )
        }
        let topLeft = toImage(CGPoint(x: frame.minX, y: frame.minY))
        let bottomRight = toImage(CGPoint(x: frame.maxX, y: frame.maxY))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let crop = CGRect(x: topLeft.x, y: topLeft.y,
                          width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y)
            .intersection(bounds)
        guard crop.width > 0, crop.height > 0 else { return nil }
        let drawScale = min(1, outputEdge / max(crop.width, crop.height))
        let outSize = CGSize(width: max(1, (crop.width * drawScale).rounded()),
                             height: max(1, (crop.height * drawScale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
        return renderer.image { _ in
            let s = outSize.width / crop.width
            image.draw(in: CGRect(x: -crop.minX * s, y: -crop.minY * s,
                                  width: w * s, height: h * s))
        }
    }
}

/// One of the eight crop-frame handles. Corners and edges resize the
/// frame freely; width and height are independent.
private enum ResizeHandle: CaseIterable, Hashable {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, bottom, left, right

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomLeft, .bottomRight: return true
        default: return false
        }
    }

    var isHorizontalEdge: Bool { self == .top || self == .bottom }
}

/// A full rect with a hole in the shape of the crop frame, for dimming
/// everything outside the frame. Filled with an even-odd fill so the
/// frame stays clear.
private struct CropDimShape: Shape {
    var frame: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRect(frame)
        return path
    }
}
#endif
