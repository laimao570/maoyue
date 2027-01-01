import SwiftUI

/// One row of the quality quick floating panel.
struct QualityPanelRow: Identifiable {
    let id: String
    let title: String
    let isSelected: Bool
    let action: () -> Void
}

/// 快捷浮层 for switching audio quality: tapping the quality badge
/// floats this panel up in place inside the player page — no sheet
/// sliding up, no system Menu popping — and picking a tier (or
/// tapping the badge again)dismisses it without interrupting playback.
/// Experience borrowed from zhay1/Coda-Public (see README thanks).
struct QualityFloatingPanel: View {
    let rows: [QualityPanelRow]
    let statusText: String?
    let retryTitle: String?
    let retryAction: (() -> Void)?
    /// 音质透明账本 rows (real recorded data only, 未记录 when a
    /// field was never recorded). Empty hides the section.
    var ledgerLines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !ledgerLines.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(ledgerLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: index == 0 ? 13 : 12,
                                          weight: index == 0 ? .semibold : .regular))
                            .foregroundStyle(.white.opacity(index == 0 ? 0.95 : 0.72))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider().overlay(Color.white.opacity(0.14))
            }
            ForEach(rows) { row in
                Button {
                    row.action()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .opacity(row.isSelected ? 1 : 0)
                            .frame(width: 14)
                        Image(systemName: "waveform")
                            .font(.system(size: 10, weight: .semibold))
                        Text(row.title)
                            .font(.system(size: 14, weight: row.isSelected ? .semibold : .regular))
                        Spacer(minLength: 12)
                    }
                    .foregroundStyle(.white.opacity(row.isSelected ? 1 : 0.82))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        row.isSelected ? Color.white.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let statusText {
                Text(statusText)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.65))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
            }
            if let retryTitle, let retryAction {
                Button(retryTitle) { retryAction() }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(minWidth: 200, maxWidth: 300)
        // Floating over the artwork backdrop: regular Liquid Glass on
        // OS 26+, legacy glass below. The selected row keeps a plain
        // translucent fill — no glass stacked on glass.
        .liquidGlass(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
    }
}

extension View {
    /// Anchors the quality panel above the badge it belongs to,
    /// floating over the player page content.
    func qualityFloatingPanel(isPresented: Bool,
                              rows: [QualityPanelRow],
                              statusText: String?,
                              retryTitle: String? = nil,
                              retryAction: (() -> Void)? = nil,
                              ledgerLines: [String] = []) -> some View {
        overlay(alignment: .bottom) {
            if isPresented {
                QualityFloatingPanel(rows: rows, statusText: statusText,
                                     retryTitle: retryTitle,
                                     retryAction: retryAction,
                                     ledgerLines: ledgerLines)
                    .offset(y: -40)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .zIndex(10)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: isPresented)
    }
}
