#if os(macOS)
import SwiftUI

struct AutoMixSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsCollapsibleSection("AutoMix") {
            SettingsToggleRow(icon: "arrow.triangle.swap", title: "AutoMix",
                              subtitle: "让歌曲丝滑衔接，让听感更流畅",
                              isOn: $settings.automixEnabled)
            if settings.automixEnabled {
                SettingsToggleRow(icon: "arrow.left.arrow.right", title: "自动过渡",
                                  subtitle: nil,
                                  isOn: $settings.automixTransitionsEnabled)
                SettingsToggleRow(icon: "list.number", title: "智能顺序",
                                  subtitle: "按歌曲契合度排序，会增加网络用量。",
                                  isOn: $settings.automixOrderEnabled)
                SettingsToggleRow(icon: "speaker.wave.2", title: "响度均衡",
                                  subtitle: nil,
                                  isOn: $settings.loudnessCompensationEnabled)
            }
        }
    }
}
#endif
