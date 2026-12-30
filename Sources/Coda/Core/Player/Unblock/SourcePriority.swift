import Foundation

/// 音源优先级与开关（学 Coda 分支的混排做法，独立实现）：
/// 官方平台与第三方自定义音源混在同一条顺序里，可开关、可拖动排序。
/// 「优先歌曲原属平台」开启时先直查原属平台，关闭时按下方顺序竞速优选。
enum SourcePriorityEntry: Identifiable, Hashable {
    case platform(MusicProvider)
    case custom(String)
    var id: String {
        switch self {
        case .platform(let p): return "platform:\(p.rawValue)"
        case .custom(let id): return "custom:\(id)"
        }
    }
}

@MainActor
final class SourcePriorityStore: ObservableObject {
    static let shared = SourcePriorityStore()
    /// 参与选源竞速的官方平台（波点无跨平台音源，不混排）。
    static let platforms: [MusicProvider] = [.netease, .qq, .kugou, .qishui, .kuwo, .migu, .bilibili, .apple]

    @Published var preferOriginal: Bool {
        didSet { UserDefaults.standard.set(preferOriginal, forKey: SourcePriority.preferOriginalKey) }
    }
    @Published private(set) var disabledPlatforms: Set<String> {
        didSet { UserDefaults.standard.set(Array(disabledPlatforms), forKey: SourcePriority.disabledKey) }
    }
    @Published private(set) var order: [String] {
        didSet { UserDefaults.standard.set(order, forKey: SourcePriority.orderKey) }
    }

    private init() {
        let d = UserDefaults.standard
        preferOriginal = d.object(forKey: SourcePriority.preferOriginalKey) as? Bool ?? true
        disabledPlatforms = Set(d.stringArray(forKey: SourcePriority.disabledKey) ?? [])
        order = d.stringArray(forKey: SourcePriority.orderKey) ?? []
    }

    /// 混排后的完整顺序：已保存顺序优先，新导入音源追加在后，已删除的剔除。
    /// 从未排过时保持旧行为：自定义音源在官方平台之前（原属平台仍由开关决定先行）。
    func entries(customs: [CustomSource]) -> [SourcePriorityEntry] {
        let valid = Set(customs.map { "custom:\($0.id)" } + Self.platforms.map { "platform:\($0.rawValue)" })
        var ids = order.filter { valid.contains($0) }
        let fallback = customs.map { "custom:\($0.id)" } + Self.platforms.map { "platform:\($0.rawValue)" }
        for id in fallback where !ids.contains(id) { ids.append(id) }
        return ids.compactMap { id in
            if id.hasPrefix("platform:") {
                return MusicProvider(rawValue: String(id.dropFirst(9))).map(SourcePriorityEntry.platform)
            }
            return .custom(String(id.dropFirst(7)))
        }
    }

    func move(customs: [CustomSource], fromOffsets: IndexSet, toOffset: Int) {
        var ids = entries(customs: customs).map(\.id)
        ids.move(fromOffsets: fromOffsets, toOffset: toOffset)
        order = ids
    }

    func isPlatformEnabled(_ provider: MusicProvider) -> Bool { !disabledPlatforms.contains(provider.rawValue) }
    func setPlatformEnabled(_ provider: MusicProvider, _ enabled: Bool) {
        if enabled { disabledPlatforms.remove(provider.rawValue) } else { disabledPlatforms.insert(provider.rawValue) }
    }
}

/// 供选源竞速在任意线程读取的快照口径。
enum SourcePriority {
    static let preferOriginalKey = "settings.sourcePriority.preferOriginal"
    static let disabledKey = "settings.sourcePriority.disabledPlatforms"
    static let orderKey = "settings.sourcePriority.order"

    static var preferOriginal: Bool {
        UserDefaults.standard.object(forKey: preferOriginalKey) as? Bool ?? true
    }
    static func isPlatformEnabled(_ provider: MusicProvider) -> Bool {
        !(UserDefaults.standard.stringArray(forKey: disabledKey) ?? []).contains(provider.rawValue)
    }
    /// 条目在混排顺序中的名次；未保存过顺序时自定义在前、平台按默认序。
    static func rank(of entryID: String) -> Int {
        let saved = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        if let index = saved.firstIndex(of: entryID) { return index }
        if entryID.hasPrefix("custom:") { return saved.count }
        let platforms = SourcePriorityStore.platforms.map { "platform:\($0.rawValue)" }
        return saved.count + 100 + (platforms.firstIndex(of: entryID) ?? 99)
    }
    /// 自定义与跨平台谁先出发：看混排里第一个启用的条目是谁。
    static func customBeforeCross(enabledCustomIDs: [String]) -> Bool {
        guard !enabledCustomIDs.isEmpty else { return false }
        let customRank = enabledCustomIDs.map { rank(of: "custom:\($0)") }.min() ?? Int.max
        let platformRank = SourcePriorityStore.platforms
            .filter(isPlatformEnabled)
            .map { rank(of: "platform:\($0.rawValue)") }.min() ?? Int.max
        return customRank < platformRank
    }
    /// 原属平台是否先行：开关开启恒先行；关闭时看混排第一个启用条目。
    static func officialFirst(enabledCustomIDs: [String]) -> Bool {
        if preferOriginal { return true }
        return !customBeforeCross(enabledCustomIDs: enabledCustomIDs)
    }
}
