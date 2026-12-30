import SwiftUI

/// The 关注 / 粉丝 list behind the profile stats on the 我的 page.
/// Data is fetched live on every open; nothing is cached.
/// NetEase: `/user/follows`, `/user/followeds` (rows navigate to the user
/// page). QQ: `friend_follow_or_listen_list.fcg` (rows are plain — QQ has
/// no in-app user page). Platforms without a follow/fan list API never
/// show the stats row, so this list is never opened for them.
struct ProfileFollowListView: View {
    enum Kind: Identifiable, Hashable {
        case follows
        case followeds

        var id: Self { self }

        var title: String {
            switch self {
            case .follows: return String(localized: "关注")
            case .followeds: return String(localized: "粉丝")
            }
        }
    }

    /// Which account's list to show.
    enum Source: Hashable {
        case netease(uid: Int)
        case qq(uin: String)
    }

    let kind: Kind
    let source: Source
    @Environment(\.dismiss) private var dismiss

    @State private var users: [FollowListUser] = []
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    /// This sheet owns its own NavigationStack, so it needs its own path:
    /// the main window's openDestination appends to the selected tab's
    /// stack, hidden behind this sheet.
    @State private var path: [Destination] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if isLoading, users.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在加载…").foregroundStyle(.secondary)
                    }
                } else if let errorMessage, users.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load(reset: true) } }
                            .compatGlassButtonStyle()
                    }
                    .padding()
                } else if users.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.2")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(kind == .follows ? "还没有关注任何人" : "还没有粉丝")
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                } else {
                    List(users) { user in
                        Group {
                            if let userID = user.userID, userID > 0 {
                                NavigationLink(value: Destination.user(userID)) {
                                    followRow(user)
                                }
                            } else if user.userID == 0 {
                                // Cancelled NetEase account: no profile page exists.
                                Button {
                                    ToastCenter.shared.show(String(localized: "该账号已注销"))
                                } label: {
                                    followRow(user)
                                }
                                .buttonStyle(.plain)
                            } else {
                                // QQ row: no in-app user page, plain row.
                                followRow(user)
                            }
                        }
                        .onAppear {
                            if user == users.last { Task { await loadMore() } }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await load(reset: true) }
                }
            }
            .navigationTitle(kind.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if isLoadingMore { ProgressView().padding(.bottom, 12) }
            }
            // navigationDestination must be registered on a view INSIDE the
            // NavigationStack, not on the stack itself: attached to the stack,
            // pushes silently do nothing (the follows/followers rows tapped
            // with no effect in beta.4). Same placement as the main window
            // stacks (IOSMainWindow.tabStack, MainWindow detailStack).
            .appDestinations()
        }
        // Sheet-local openDestination, on the NavigationStack itself (not
        // on the content inside it): pushed destinations are children of
        // the stack, not descendants of the content, so an environment
        // value set on the content never reaches them — the singer
        // profile's section chevrons kept the global destination and
        // pushed onto the tab stack behind this sheet (tap did nothing
        // until the sheet was dismissed, then the page appeared behind
        // it). Same placement as the Settings sheet (LibraryView).
        .environment(\.openDestination, openDestination)
        .task { await load(reset: true) }
    }

    private func openDestination(_ destination: Destination) {
        path.appendIfNotCurrent(destination)
    }

    private func followRow(_ user: FollowListUser) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: user.avatarUrl?.resizedImageURL(96), animated: false) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .foregroundStyle(.secondary)
            }
            .frame(width: 44, height: 44)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(user.nickname)
                        .font(.headline)
                        .lineLimit(1)
                    if user.mutual {
                        Text("互相关注")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
                if let signature = user.signature, !signature.isEmpty {
                    Text(signature)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func load(reset: Bool) async {
        guard reset else { return }
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await fetch(offset: 0)
            users = page.users
            hasMore = page.more
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard hasMore, !isLoadingMore, !isLoading else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await fetch(offset: users.count)
            users += page.users.filter { !users.contains($0) }
            hasMore = page.more
        } catch {
            // Keep the loaded rows; a toast is enough for a failed next page.
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    private func fetch(offset: Int) async throws -> (users: [FollowListUser], more: Bool) {
        switch source {
        case .netease(let uid):
            switch kind {
            case .follows:
                let page = try await NeteaseAPI.userFollows(uid: uid, offset: offset)
                return (page.users.map(FollowListUser.init(netease:)), page.more)
            case .followeds:
                let page = try await NeteaseAPI.userFolloweds(uid: uid, offset: offset)
                return (page.users.map(FollowListUser.init(netease:)), page.more)
            }
        case .qq(let uin):
            let page = try await QQMusicAPI.shared.socialUsers(uin: uin, fans: kind == .followeds, offset: offset)
            return (page.users.map(FollowListUser.init(qq:)), page.hasMore)
        }
    }
}

/// One row of the follow/fan list, from any platform.
/// `userID` is the NetEase uid for navigation; nil for platforms without
/// an in-app user page (QQ); 0 marks a cancelled NetEase account.
struct FollowListUser: Identifiable, Hashable {
    let id: String
    let userID: Int?
    let nickname: String
    let avatarUrl: String?
    let signature: String?
    let mutual: Bool

    init(netease user: NeteaseAPI.FollowUser) {
        id = String(user.userId)
        userID = user.userId
        nickname = user.nickname
        avatarUrl = user.avatarUrl
        signature = user.signature
        mutual = user.mutual == true
    }

    init(qq user: QQMusicAPI.QQFollowUser) {
        id = user.uin
        userID = nil
        nickname = user.nickname
        avatarUrl = user.avatarUrl
        signature = user.signature
        mutual = false
    }
}
