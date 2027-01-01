import Foundation

enum MusicMembership: String, Codable {
    case qishuiVIP = "汽水会员"
    case bodianVIP = "波点会员"
    case bodianBigVIP = "波点大会员"
    case unknown = "会员状态未知"
    case none = "非会员"
    case neteasePackage = "音乐包"
    case neteaseVIP = "黑胶VIP"
    case neteaseSVIP = "黑胶SVIP"
    case qqGreen = "绿钻"
    case qqDeluxe = "豪华绿钻"
    case qqSuper = "超级会员"
    case kugouVIP = "VIP会员"
    case kugouDeluxe = "豪华VIP"
    case kugouSuper = "超级VIP"
    case kugouConcept = "概念版VIP"
    case kugouChangting = "畅听VIP"
    case bilibiliVIP = "大会员"
    case bilibiliAnnualVIP = "年度大会员"
    case appleMusic = "Apple Music 订阅"
    case kuwoVIP = "酷我VIP"
    case kuwoDeluxe = "酷我豪华VIP"

    var isMember: Bool { self != .unknown && self != .none }

    /// Old snapshots may carry a tier from a platform that has since
    /// been removed; read those as unknown instead of failing the
    /// whole saved-account decode.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MusicMembership(rawValue: raw) ?? .unknown
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Badge wording. The raw values are persisted in saved accounts and
    /// login transfers, so they must not change; Apple Music's stored
    /// 「Apple Music 订阅」 reads as a grey feature label on the card, so
    /// the badge says 「订阅会员」 like every other platform's member tier.
    var displayTitle: String { self == .appleMusic ? "订阅会员" : rawValue }

    static func netease(_ response: [String: Any], now: Date = Date()) -> Self {
        guard integer(response["code"]) == 200, let data = response["data"] as? [String: Any] else { return .unknown }
        let products: [(String, Self)] = [("redplus", .neteaseSVIP), ("associator", .neteaseVIP), ("musicPackage", .neteasePackage)]
        var recognized = false
        for (key, tier) in products {
            guard let product = data[key] as? [String: Any], let end = expiry(product["expireTime"]) else { continue }
            recognized = true
            if end > now { return tier }
        }
        return recognized ? .none : .unknown
    }

    static func qq(_ response: [String: Any], now: Date = Date()) -> Self {
        guard integer(response["code"]) == 0,
              let rpc = response["req_0"] as? [String: Any], integer(rpc["code"]) == 0,
              let data = rpc["data"] as? [String: Any], let identity = data["identity"] as? [String: Any] else { return .unknown }
        func active(_ flag: String, end: String) -> Bool {
            guard (integer(identity[flag]) ?? 0) > 0 else { return false }
            return expiry(identity[end]).map { $0 > now } ?? true
        }
        // `svip` is a green-diamond identity in this RPC. The separate
        // HugeVip flag identifies QQ Music's super subscription.
        if active("HugeVip", end: "HugeVipEnd") { return .qqSuper }
        if active("LMFlag", end: "LMEnd") || active("svip", end: "overdate") { return .qqDeluxe }
        if active("vip", end: "overdate") { return .qqGreen }
        let flags = ["HugeVip", "LMFlag", "svip", "vip"].compactMap { integer(identity[$0]) }
        return flags.isEmpty ? .unknown : .none
    }

    static func kugou(_ response: [String: Any], now: Date = Date()) -> Self {
        guard integer(response["status"]) == 1,
              let data = response["data"] as? [String: Any] else { return .unknown }
        // get_union_vip returns one entry per product in `busi_vip`
        // (svip = 概念版VIP, tvip = 畅听VIP, plus dvip/qvip day entries);
        // the top-level vip_type only reflects the concept product, so a
        // 畅听VIP-only account reads vip_type 0 there and must not be
        // reported as 非会员.
        let entries = data["busi_vip"] as? [[String: Any]] ?? []
        var activeProducts = Set<String>()
        for entry in entries {
            guard let product = (entry["product_type"] as? String)?.lowercased() else { continue }
            let end = expiry(entry["expire_time"] ?? entry["vip_end_time"] ?? entry["end_time"]
                             ?? entry["expire_date"] ?? entry["overdate"])
            let flagged = (integer(entry["vip_type"]) ?? integer(entry["is_vip"]) ?? 0) > 0
            if end.map({ $0 > now }) ?? flagged { activeProducts.insert(product) }
        }
        let type = integer(data["vip_type"])
        let topExpired = expiry(data["expire_time"] ?? data["vip_end_time"]).map { $0 <= now } ?? false
        if let type, type > 0, !topExpired {
            if let name = data["vip_name"] as? String {
                if name == "超级VIP" { return .kugouSuper }
                if name == "豪华VIP" { return .kugouDeluxe }
            }
            // get_union_vip's 6 means super VIP; the product code `svip`
            // instead names the concept-edition subscription.
            switch type {
            case 6: return .kugouSuper
            case 11: return .kugouDeluxe
            default: return .kugouVIP
            }
        }
        if activeProducts.contains("svip") { return .kugouConcept }
        if activeProducts.contains("tvip") { return .kugouChangting }
        if !activeProducts.isEmpty { return .kugouVIP }
        if type != nil || !entries.isEmpty { return .none }
        return .unknown
    }

    /// Kuwo account payloads nest the VIP flags differently per
    /// endpoint (vip endpoint vs playlist sync), so scan recursively
    /// for explicit flags only. Absent flags stay unknown here;
    /// the caller turns a successful vip answer with no member
    /// evidence into 非会员.
    static func kuwo(_ response: Any, now: Date = Date()) -> Self {
        var sawFlag = false
        var deluxe = false
        var member = false
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (key, item) in dict {
                    let k = key.lowercased()
                    if ["isvip","is_vip","vip","vipstatus","vip_status"].contains(k) {
                        if let n = integer(item) { sawFlag = true; if n > 0 { member = true } }
                        else if let t = item as? String {
                            let v = t.lowercased()
                            if v == "true" || v == "1" { sawFlag = true; member = true }
                            else if v == "false" || v == "0" { sawFlag = true }
                        } else if let b = item as? Bool { sawFlag = true; if b { member = true } }
                    }
                    if ["viptype","vip_type","level","viplabel","vip_label","vipname","vip_name"].contains(k) {
                        let t = (item as? String) ?? integer(item).map(String.init) ?? ""
                        if t.contains("豪华") || t == "2" || t.lowercased() == "deluxe" { sawFlag = true; member = true; deluxe = true }
                        else if t.contains("VIP") || t == "1" { sawFlag = true; member = true }
                        else if t == "0" || t.uppercased() == "GENERAL" { sawFlag = true }
                    }
                    if ["expiretime","expire_time","vipendtime","vip_end_time","expireat","expire_at","endtime"].contains(k),
                       let end = expiry(item) {
                        sawFlag = true
                        if end > now { member = true }
                    }
                    walk(item)
                }
            } else if let list = value as? [Any] {
                // Playlist rows are not membership evidence.
                for item in list.prefix(3) { walk(item) }
            }
        }
        walk(response)
        if deluxe { return .kuwoDeluxe }
        if member { return .kuwoVIP }
        return sawFlag ? .none : .unknown
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func expiry(_ value: Any?) -> Date? {
        if let number = value as? NSNumber { return timestamp(number.doubleValue) }
        guard let text = value as? String else { return nil }
        if text.count != 8, let number = Double(text) { return timestamp(number) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "yyyyMMdd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func timestamp(_ number: Double) -> Date {
        // Some endpoints send the expiry as a bare YYYYMMDD number
        // (20271231), which as epoch seconds lands in 1970 and read
        // as long-expired membership.
        if number == number.rounded(), (20_000_101...20_991_231).contains(Int(number)) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = "yyyyMMdd"
            if let date = formatter.date(from: String(Int(number))) { return date }
        }
        return Date(timeIntervalSince1970: number > 100_000_000_000 ? number / 1000 : number)
    }
}

struct MusicMembershipSnapshot: Codable, Equatable {
    let membership: MusicMembership
    let checkedAt: Date
}
