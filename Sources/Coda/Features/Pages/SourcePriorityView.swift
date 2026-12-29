import SwiftUI

/// 音源优先级与开关：官方平台与第三方音源混排，开关与拖动排序都真接选源竞速。
struct SourcePriorityView: View {
    @ObservedObject private var priority = SourcePriorityStore.shared
    @ObservedObject private var customStore = CustomSourceStore.shared
    #if os(iOS)
    @State private var editMode: EditMode = .active
    #endif

    var body: some View {
        List {
            Section {
                Toggle("优先歌曲原属平台", isOn: $priority.preferOriginal)
            } footer: {
                Text("开启时优先直查原属平台；关闭时按下方顺序并发优选。")
            }
            Section("优选顺序与开关") {
                ForEach(priority.entries(customs: customStore.sources)) { entry in
                    row(entry)
                }
                .onMove { priority.move(customs: customStore.sources, fromOffsets: $0, toOffset: $1) }
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .navigationTitle("音源优先级与开关")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private func row(_ entry: SourcePriorityEntry) -> some View {
        switch entry {
        case .platform(let provider):
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.name).lineLimit(1)
                    Text("官方平台").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { priority.isPlatformEnabled(provider) },
                    set: { priority.setPlatformEnabled(provider, $0) }))
                    .labelsHidden()
            }
        case .custom(let id):
            if let source = customStore.sources.first(where: { $0.id == id }) {
                HStack(spacing: 12) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.red)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.name).lineLimit(1)
                        Text("第三方音源").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { source.isEnabled },
                        set: { customStore.setEnabled(source.id, $0) }))
                        .labelsHidden()
                }
            }
        }
    }
}
