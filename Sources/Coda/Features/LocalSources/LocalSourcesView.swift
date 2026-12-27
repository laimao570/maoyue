// SPDX-License-Identifier: AGPL-3.0-or-later
// 本地与服务器：导入本地音频文件、添加 WebDAV 服务器（NAS / 支持
// WebDAV 的网盘）并浏览加入曲库。无公开接口的网盘不接入，如实说明。

import SwiftUI
import UniformTypeIdentifiers

struct LocalSourcesView: View {
    @ObservedObject private var store = LocalSourceStore.shared
    @State private var showsImporter = false
    @State private var showsAddServer = false
    @State private var browsingServer: WebDAVServer?
    @State private var notice: String?

    var body: some View {
        List {
            Section {
                Button {
                    showsImporter = true
                } label: {
                    Label("导入本地音频文件", systemImage: "doc.badge.plus")
                }
                Button {
                    showsAddServer = true
                } label: {
                    Label("添加 WebDAV 服务器", systemImage: "server.rack")
                }
            } header: {
                Text("添加来源")
            } footer: {
                Text("本地文件会复制进Meowlody。WebDAV 可连接 NAS 及支持 WebDAV 的网盘；阿里云盘、百度网盘等没有公开接口，暂未接入。服务器密码只保存在本机钥匙串。")
            }

            if !store.servers.isEmpty {
                Section("服务器") {
                    ForEach(store.servers) { server in
                        Button {
                            browsingServer = server
                        } label: {
                            HStack {
                                Label(server.name, systemImage: "externaldrive.connected.to.line.below")
                                Spacer()
                                Text(server.hostLabel)
                                    .font(.caption).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        offsets.map { store.servers[$0] }.forEach(store.removeServer)
                    }
                }
            }

            Section("我的曲库") {
                if store.records.isEmpty {
                    Text("还没有本地或服务器歌曲。导入文件，或从服务器浏览添加。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.records) { record in
                        Button {
                            play(record)
                        } label: {
                            HStack(spacing: 12) {
                                artwork(record)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.title).lineLimit(1)
                                    Text(subtitle(record))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(record.sourceLabel)
                                    .font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.07), in: Capsule())
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        offsets.map { store.records[$0] }.forEach(store.remove)
                    }
                }
            }
        }
        .navigationTitle("本地与服务器")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [.audio, .mp3, .mpeg4Audio, .wav, .aiff],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task {
                    let outcome = await store.importFiles(urls)
                    notice = outcome.failures.isEmpty
                        ? "已导入 \(outcome.imported) 首"
                        : "已导入 \(outcome.imported) 首，\(outcome.failures.count) 个文件无法读取"
                }
            case .failure(let error):
                notice = error.localizedDescription
            }
        }
        .sheet(isPresented: $showsAddServer) {
            AddWebDAVServerView { notice = $0 }
        }
        .sheet(item: $browsingServer) { server in
            WebDAVBrowserView(server: server)
        }
        .alert("提示", isPresented: Binding(
            get: { notice != nil }, set: { if !$0 { notice = nil } }
        )) {
            Button("好", role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private func subtitle(_ record: LocalTrackRecord) -> String {
        [record.artist, record.album].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private func artwork(_ record: LocalTrackRecord) -> some View {
        if let url = store.artworkURL(for: record) {
            CachedAsyncImage(url: url) { placeholder }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            placeholder.frame(width: 44, height: 44)
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color(red: 0.102, green: 0.431, blue: 0.878).opacity(0.15))
            .overlay {
                Image(systemName: "music.note")
                    .foregroundStyle(Color(red: 0.102, green: 0.431, blue: 0.878))
            }
    }

    private func play(_ record: LocalTrackRecord) {
        let tracks = store.tracks
        PlayerService.shared.play(tracks: tracks, source: .none, startAt: record.track)
    }
}

private struct AddWebDAVServerView: View {
    @Environment(\.dismiss) private var dismiss
    var onDone: (String) -> Void

    @State private var name = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称（可选）", text: $name)
                    TextField("服务器地址，如 https://nas.example.com:5006/music", text: $address)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("用户名", text: $username)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                } footer: {
                    Text("保存前会先连接测试。密码只存入本机钥匙串，不写入曲库文件。")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("添加 WebDAV 服务器")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(testing ? "连接中…" : "测试并保存") { save() }
                        .disabled(testing || address.isEmpty)
                }
            }
        }
    }

    private func save() {
        testing = true
        error = nil
        Task {
            do {
                let server = try LocalSourceStore.shared.addServer(
                    name: name, address: address, username: username, password: password)
                do {
                    _ = try await LocalSourceStore.shared.browse(server: server)
                    onDone("已添加服务器「\(server.name)」")
                    dismiss()
                } catch {
                    LocalSourceStore.shared.removeServer(server)
                    self.error = "连接失败：\(error.localizedDescription)"
                }
            } catch {
                self.error = error.localizedDescription
            }
            testing = false
        }
    }
}

private struct WebDAVBrowserView: View {
    let server: WebDAVServer
    @Environment(\.dismiss) private var dismiss
    @State private var path: [URL] = []
    @State private var entries: [WebDAVEntry] = []
    @State private var loading = true
    @State private var error: String?
    @State private var addedCount = 0

    private var currentDirectory: URL { path.last ?? server.baseURL ?? URL(fileURLWithPath: "/") }

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    HStack { ProgressView(); Text("正在读取目录…") }
                } else if let error {
                    Text(error).foregroundStyle(.red)
                } else if entries.isEmpty {
                    Text("这个目录是空的").foregroundStyle(.secondary)
                } else {
                    ForEach(entries) { entry in
                        row(entry)
                    }
                }
            }
            .navigationTitle(path.isEmpty ? server.name : currentDirectory.lastPathComponent)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(path.isEmpty ? "完成" : "返回上级") {
                        if path.isEmpty { dismiss() } else { path.removeLast(); load() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("全部加入曲库") { addAllAudio() }
                        .disabled(!entries.contains(where: \.isAudio))
                }
            }
            .task { load() }
        }
    }

    @ViewBuilder
    private func row(_ entry: WebDAVEntry) -> some View {
        if entry.isDirectory {
            Button {
                path.append(entry.url)
                load()
            } label: {
                Label(entry.name, systemImage: "folder")
            }
            .buttonStyle(.plain)
        } else {
            HStack {
                Label(entry.name, systemImage: entry.isAudio ? "music.note" : "doc")
                    .foregroundStyle(entry.isAudio ? .primary : .secondary)
                Spacer()
                if entry.isAudio {
                    Button("加入") {
                        LocalSourceStore.shared.addWebDAVTrack(server: server, entry: entry)
                        addedCount += 1
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func addAllAudio() {
        for entry in entries where entry.isAudio {
            LocalSourceStore.shared.addWebDAVTrack(server: server, entry: entry)
            addedCount += 1
        }
    }

    private func load() {
        loading = true
        error = nil
        Task {
            do {
                entries = try await LocalSourceStore.shared.browse(
                    server: server, directory: currentDirectory)
            } catch {
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
