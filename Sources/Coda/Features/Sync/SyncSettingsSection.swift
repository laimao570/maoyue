import SwiftUI
import UniformTypeIdentifiers

struct SyncSettingsSection: View {
    @ObservedObject private var sync = SyncService.shared
    @State private var showDirectoryPicker = false
    @State private var connectionError: String?

    private var errorMessage: String? { connectionError ?? sync.errorMessage }

    var body: some View {
        SettingsCollapsibleSection("iCloud") {
            SettingsToggleRow(icon: "arrow.triangle.2.circlepath.icloud.fill", title: "同步",
                              subtitle: "在设备间接续播放，同步设置与登录账号。开启后请选择 iCloud Drive 中的文件夹，各设备选同一个",
                              isOn: Binding(
                                get: { sync.enabled },
                                set: { enabled in
                                    Task {
                                        connectionError = nil
                                        if enabled {
                                            do { showDirectoryPicker = try await !sync.enable() }
                                            catch is CancellationError { return }
                                            catch { connectionError = error.localizedDescription }
                                        } else { await sync.disable() }
                                    }
                                }
                              ))
            if !sync.connected, sync.enabled || errorMessage != nil {
                Button {
                    showDirectoryPicker = true
                } label: {
                    // 与同步行同一类标题：前面同样带Meowlody 蓝图标块，不裸奔。
                    HStack(spacing: SettingsLayout.iconSpacing) {
                        SettingsRowIcon(icon: "arrow.clockwise.circle.fill")
                        Text("重新连接")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .controlSize(.small)
                #endif
            }
            if let error = errorMessage {
                Text(error)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
                    .padding(.leading, SettingsLayout.titleLeading)
            }
        }
        .fileImporter(isPresented: $showDirectoryPicker, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let directory):
                connectionError = nil
                Task { await sync.connect(to: directory) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    connectionError = error.localizedDescription
                }
            }
        }
    }
}
