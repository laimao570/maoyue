import Foundation

/// Follow/fan counts for the own profile header on platforms whose profile
/// API is not NetEase. NetEase reads these from `UserDetailResponse`
/// instead. Counts are optional: a platform that does not expose a count
/// shows only what it provides — never a faked number.
struct ProfileSocialStats {
    let follows: Int?
    let followeds: Int?
}
