import SwiftUI

/// Nested inside the player menu / settings row, so presentation is the
/// system Menu's own — on OS 26+ that menu is already Liquid Glass.
/// Deliberately no custom glass on the label: wrapping a menu row label in
/// glassEffect breaks the menu's own highlight and hit area.
struct SleepTimerMenu: View {
    @ObservedObject private var player: PlayerService
    @ObservedObject private var sleepTimer: SleepTimer

    /// 设置页行首已有统一图标块时只露标题，让标题与各行标题同列对齐。
    var titleOnly = false

    init(player: PlayerService, titleOnly: Bool = false) {
        _player = ObservedObject(wrappedValue: player)
        _sleepTimer = ObservedObject(wrappedValue: player.sleepTimer)
        self.titleOnly = titleOnly
    }

    var body: some View {
        Menu {
            if let activeStatus {
                Label(activeStatus, systemImage: "timer")
                    .disabled(true)
                Divider()
            }

            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                Button(String(localized: "\(minutes) 分钟")) {
                    sleepTimer.schedule(afterMinutes: minutes)
                }
                .disabled(!player.hasCurrentTrack)
            }

            Button {
                sleepTimer.scheduleAtEndOfCurrentTrack()
            } label: {
                Label("当前歌曲结束时停止", systemImage: "music.note")
            }
            .disabled(!player.hasCurrentTrack)

            if sleepTimer.state.isActive {
                Divider()
                Button("取消睡眠定时", role: .destructive) {
                    sleepTimer.cancel()
                }
            }
        } label: {
            if titleOnly {
                Text(menuTitle)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
            } else {
                Label(menuTitle, systemImage: sleepTimer.state.isActive ? "timer.circle.fill" : "timer")
            }
        }
        .disabled(!player.hasCurrentTrack && !sleepTimer.state.isActive)
    }

    private var menuTitle: String {
        switch sleepTimer.state {
        case .inactive:
            return String(localized: "睡眠定时")
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "睡眠定时（剩余 %@）"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "睡眠定时（本曲结束）")
        }
    }

    private var activeStatus: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "剩余 %@"),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "将在当前歌曲结束时停止")
        }
    }

    private var remainingDuration: String {
        guard case .countdown(let deadline) = sleepTimer.state else { return "" }
        return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
    }
}
