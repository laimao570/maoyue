import Foundation

/// How the player page volume slider behaves.
///
/// Mirrors MeloX's `PlayerVolumeControlMode`: the slider either drives the
/// system volume (the same volume the device buttons control), an app volume
/// that is independent of the system volume, or is not shown at all.
enum PlaybackVolumeControlMode: String, CaseIterable, Identifiable {
    case hidden
    case independent
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hidden: return "不显示"
        case .independent: return "独立音量"
        case .system: return "系统音量"
        }
    }

    var description: String {
        switch self {
        case .hidden: return "播放器不显示音量滑杆，音量由系统控制。"
        case .independent: return "播放器音量独立于系统音量，并会记住上次设置。"
        case .system: return "播放器显示系统音量滑杆，与设备音量键控制同一音量。"
        }
    }
}
