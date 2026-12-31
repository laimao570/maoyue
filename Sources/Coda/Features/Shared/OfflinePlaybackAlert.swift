import Combine
import SwiftUI

struct OfflinePlaybackAlert: ViewModifier {
    // Not observed whole: that invalidated the root (and every
    // tab) on each progress publish. Mirror only the issue.
    let player: PlayerService
    @State private var issue: OfflinePlaybackIssue?
    let onDownloads: () -> Void
    var enabled = true

    func body(content: Content) -> some View {
        content.onReceive(player.$offlineIssue) { issue = $0 }
            .alert(title, isPresented: Binding(get: { enabled && issue != nil }, set: {
            if enabled && !$0 { player.offlineIssue = nil }
        }), presenting: enabled ? issue : nil) { issue in
            if issue.kind == .missingTrack {
                Button("播放下一首离线歌曲") { player.playNextAvailableOffline() }
            }
            Button("查看已下载") { player.offlineIssue = nil; onDownloads() }
            Button("取消", role: .cancel) { player.offlineIssue = nil }
        } message: { issue in
            if let name = issue.trackName {
                Text("《\(name)》尚未下载。连接网络后可重试，或播放队列里已下载的歌曲。")
            } else {
                Text("当前队列没有可离线播放的歌曲。连接网络后可继续，或前往已下载查看其他歌曲。")
            }
        }
    }

    private var title: String {
        issue?.kind == .emptyQueue ? String(localized: "暂无离线歌曲") : String(localized: "歌曲暂不可离线播放")
    }
}
