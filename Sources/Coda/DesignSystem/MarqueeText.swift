// SPDX-License-Identifier: AGPL-3.0-or-later
// Long-title marquee with edge fade (phase 4), designed in-house.

import SwiftUI

/// One-line text that scrolls only when it truly overflows its
/// width, fading at both edges instead of hard-truncating.
/// Short titles render exactly like a plain `Text`. The scroll
/// is a slow ping-pong with a pause at each end; Reduce Motion
/// keeps the static, tail-faded form.
struct MarqueeText: View {
    let text: String
    var font: Font = .body
    var color: Color = .white

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let overflow = textWidth - proxy.size.width
            Group {
                if overflow > 4, !reduceMotion {
                    scrollingText(overflow: overflow, width: proxy.size.width)
                } else {
                    staticText(width: proxy.size.width, overflowing: overflow > 4)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height,
                   alignment: .leading)
        }
        .background(measure)
        .clipped()
        .accessibilityLabel(text)
    }

    /// Hidden fixed-size copy that reports the natural width.
    private var measure: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .fixedSize()
            .hidden()
            .background(GeometryReader { proxy in
                Color.clear.preference(key: MarqueeWidthKey.self,
                                       value: proxy.size.width)
            })
            .onPreferenceChange(MarqueeWidthKey.self) { textWidth = $0 }
            .accessibilityHidden(true)
    }

    private func staticText(width: CGFloat, overflowing: Bool) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: width, alignment: .leading)
            .mask(edgeFade(leading: false, trailing: overflowing))
            .accessibilityHidden(true)
    }

    private func scrollingText(overflow: CGFloat, width: CGFloat) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .offset(x: offset)
            .frame(width: width, alignment: .leading)
            .mask(edgeFade(leading: offset < -2, trailing: true))
            .accessibilityHidden(true)
            .task(id: "\(text)|\(Int(overflow))") {
                await scrollLoop(overflow: overflow)
            }
    }

    /// Ping-pong: rest 1.6 s, glide to the tail at ~28 pt/s,
    /// rest, glide back. Cancelled automatically on text change.
    private func scrollLoop(overflow: CGFloat) async {
        offset = 0
        let glide = max(1.2, Double(overflow) / 28)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: glide)) { offset = -overflow }
            try? await Task.sleep(for: .seconds(glide + 1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: glide)) { offset = 0 }
            try? await Task.sleep(for: .seconds(glide))
        }
    }

    private func edgeFade(leading: Bool, trailing: Bool) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: leading ? .clear : .black, location: 0),
                .init(color: .black, location: 0.06),
                .init(color: .black, location: 0.92),
                .init(color: trailing ? .clear : .black, location: 1),
            ],
            startPoint: .leading, endPoint: .trailing)
    }
}

private struct MarqueeWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
