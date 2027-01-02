import SwiftUI

/// In-app update announcement （更新公告）.
///
/// Root cause of "软件内没有更新内容公告": the changelog only ever went to
/// the GitHub Release body (and the macOS Sparkle appcast); nothing inside
/// the app showed it. This file bundles a short, user-facing copy of each
/// version's notes, classified 修复 / 优化 / 新增， and presents it once on
/// the first launch after an update. Settings › 关于 Meowlody › 本版更新内容
/// reopens it any time.
///
/// Release checklist: add the new version's entry at the top of `entries`
/// in the same round that writes CHANGELOG.md, in plain short sentences —
/// the CHANGELOG paragraph is written for the release page, this one is
/// what the user reads on the phone.
enum WhatsNew {
    struct Entry: Identifiable {
        let version: String
        let date: String
        let sections: [Section]
        var id: String { version }
    }

    struct Section: Identifiable {
        enum Kind: String {
            case fixed = "修复"
            case improved = "优化"
            case added = "新增"

            var systemImage: String {
                switch self {
                case .fixed: return "wrench.and.screwdriver.fill"
                case .improved: return "sparkles"
                case .added: return "plus.circle.fill"
                }
            }

            var tint: Color {
                switch self {
                case .fixed: return .orange
                case .improved: return Theme.accent
                case .added: return .green
                }
            }
        }

        let kind: Kind
        let items: [String]
        var id: String { kind.rawValue }
    }

    /// Newest first.
    static let entries: [Entry] = [
        Entry(version: "1.6.0", date: "2027-01-03", sections: [
            Section(kind: .fixed, items: [
                "歌单详情的大海报会动了：封面有官方动态的歌单，进详情就能看到动态封面，不再只有播放页和锁屏才动。",
                "设置页的账号管理回来了，就在快捷插件上面，不再被标题栏盖住。",
            ]),
        ]),
        Entry(version: "1.5.9", date: "2027-01-02", sections: [
            Section(kind: .fixed, items: [
                "设置里的内容行能点开了：存储详情、关于、自定义音源这些点进去正常跳转，不再只高亮没反应。",
            ]),
        ]),
        Entry(version: "1.5.8", date: "2027-01-02", sections: [
            Section(kind: .fixed, items: [
                "设置页大标题好点了：整行都能点，点标题立刻展开收起，不再迟半拍。",
                "歌单没封面就拿首歌做封面：主页、我的歌单和歌单详情大海报统一用第一首有封面的歌，不再灰占位。",
                "设置页的注小字挪到最下面了，在关于组后面；七组标题整体上挪，整页同一个底色，没有色块分界。",
            ]),
        ]),
        Entry(version: "1.5.7", date: "2027-01-02", sections: [
            Section(kind: .fixed, items: [
                "Apple Music 我的歌单喜爱歌曲和赖猫有封面了，用歌单里歌曲的真封面，主页和我的歌单页一致。",
                "官方动态封面回来了：播放页和锁屏同一张，Apple、网易、QQ 顺序按封面匹配。",
                "设置页的账号管理回来了，就在快捷插件上面，账号卡和添加、导出、导入都和原来一样。",
            ]),
        ]),
        Entry(version: "1.5.6", date: "2027-01-02", sections: [
            Section(kind: .improved, items: [
                "底栏顺序换了：主页、搜索、我的、设置，「我的」和「设置」互换位置，图标、小字和页面都跟着走，打开还是先到主页。",
            ]),
        ]),
        Entry(version: "1.5.5", date: "2027-01-02", sections: [
            Section(kind: .added, items: [
                "双击顶部回到页面最上面：四页双击大标题那一带就行，标题栏藏起来时双击顶部也管用，单击不会误触。",
            ]),
            Section(kind: .improved, items: [
                "页面往上滑时，顶上的大标题栏会暂时藏起来让内容透出来，往下滑或回到顶部就回来，四页都一样，内容不跳。",
                "设置页标题栏补了底色，滚动时内容不再透出来和注小字重叠。",
            ]),
        ]),
        Entry(version: "1.5.4", date: "2027-01-02", sections: [
            Section(kind: .fixed, items: [
                "设置点不开修好了：进设置不再被账号刷新堵住，点哪行都跟手。",
                "哔哩哔哩两个排行榜有封面了，用榜首的真封面，不再灰音符占位。",
                "主页大标题不再和滚动的列表重叠，标题栏有了底色。",
                                "歌单、收藏夹、歌手专辑封面全补齐：没封面的用首歌真封面回填，不再灰占位。",
                "设置页的注小字往下挪了，不再紧贴标题和搜索框。",
            ]),
        ]),
        Entry(version: "1.5.3", date: "2027-01-02", sections: [
            Section(kind: .fixed, items: [
                "设置点不开修好了：进设置不再被账号刷新堵住，点哪行都跟手。",
            ]),
        ]),
        Entry(version: "1.5.2", date: "2027-01-01", sections: [
            Section(kind: .fixed, items: [
                "胶囊点开立刻有过渡动画，不再先卡一下；播放页歌手名和专辑名能点开看了。",
                "断流或只有试听时，喵的接力同进度换完整版接着播，不从头来。",
                "首页某个架子失败只它自己报错重试，其他照常，旧内容不消失。",
            ]),
            Section(kind: .improved, items: [
                "封面按大小分档取图，快滑停稳再补，不串图也不卡。",
                "搜索同一首歌只出现一条，展开看八个平台版本。",
                "账号卡显示登录有效和最近验证时间，快失效轻轻提醒不弹窗。",
            ]),
            Section(kind: .added, items: [
                "歌单体检：重复、下架、试听、缺封面、现场版一扫便知，可一键修复。",
                "音质账本：点极高看官方档、实际码率和没拿到母带的原因。",
                "性能记录：设置维护与诊断里默认关，打开只记本机可导出。",
            ]),
        ]),
        Entry(version: "1.5.1", date: "2027-01-01", sections: [
            Section(kind: .fixed, items: [
                "设置小字加了「注：」放在设置下面，白色罩子去掉了。",
                "胶囊进度条和「极高」往上移了，极高保持居中。",
            ]),
        ]),
        Entry(version: "1.5.0", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "排行榜封面统一用榜首真封面，不再抽象图混排。",
                "胶囊过渡换新：胶囊长满屏成播放页，收回缩回原位。",
                "设置提示下移；酷我非会员能识别了。",
                "主页封面尺寸收小，精选方形不裁切。",
                "封面不再串图，同名不同版本各用各的。",
                "太卡卡退治理：不降画质，内存和重算都收紧。",
            ]),
            Section(kind: .improved, items: [
                "主页滚动和切页更轻，封面预取不再一涌而上。",
            ]),
        ]),
        Entry(version: "1.4.9", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "胶囊下拉不再黑一下，进入播放页也有动画了。",
                "点进度条上的爱心能正常收藏了，不会再变成改进度。",
                "我的页听歌占比八家完整显示，不再截断。",
                "Apple Music 推荐点开有内容了，歌单封面和下方头像补齐。",
                "切换音源能点开了；歌和封面不再不匹配。",
                "酷我登录能识别了，会员状态真验证；无会员的歌三方源兜底播放。",
                "酷我歌单封面补齐，主页最近播放有内容了；咪咕平台去掉，剩八个平台。",
                "小组件恢复点封面变大海报，小号大号都可以。",
            ]),
            Section(kind: .improved, items: [
                "设置搜索框移到「设置」右边；播放页下方三按钮去掉外圆只留图标。",
                "歌单并行加载，全局更流畅，胶囊动效更丝滑。",
                "切歌更快音质更高：能给无损的源优先，总是最高也预加载。",
            ]),
        ]),
        Entry(version: "1.4.8", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "切底栏标签不再卡顿重影，点哪页瞬间到哪页。",
                "右上角按钮去掉了，页面整体再上移。",
                "全局更流畅：转盘、胶囊过渡不卡了，玻璃效果保留不降画质。",
                "播放页下方三个按钮不再发糊，通透描边、图标清楚。",
                "小组件封面补齐最高画质全幅，不再蓝底音符占位；切歌进度歌词律动跟得上了。",
                "点歌单不再先报错：首次加载自动重试，骨架等待。",
                "搜索页底栏不再左右都是搜索，左主页右搜索；整体不能左右滑切页，账号还是之前样子，点卡切换不停歌。",
                "搜索页和设置页也整体上移了，四页一样高。",
            ]),
            Section(kind: .improved, items: [
                "胶囊展开收回过渡重做，封面歌名歌词爱心对应飞行。",
                "黑胶封面再加大到七成二；快捷插件并入设置列表，标题格式和其他组一致。",
            ]),
            Section(kind: .added, items: [
                "设置里新增「胶囊过渡」：液态绽放、丝滑飞入、轻盈淡入三种手感可选。",
            ]),
        ]),
        Entry(version: "1.4.7", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "Apple Music 首页能加载了：拿不到令牌时用公开榜单和本机历史兜底，不再整页报错。",
                "胶囊过渡更丝滑，不再透字重影；歌单大海报和 Apple 歌曲封面都能出图了。",
                "小组件跟得上了，切歌暂停马上刷新。",
            ]),
            Section(kind: .improved, items: [
                "底栏照 Apple Music 重做：主页、搜索、设置、我的，上滑收起下滑展开小字。",
                "右上角功能去掉页面上移，雾蒙蒙换液态玻璃；账号只在我的页，可自选头像昵称。",
            ]),
            Section(kind: .added, items: [
                "酷我、咪咕可以扫码登录了，酷我登录后同步我的歌单和我喜欢，Cookie 导入保留兜底。",
                "小组件大海报加切歌过渡和律动柱。",
            ]),
        ]),
        Entry(version: "1.4.6", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "Apple Music 歌单有封面了，首页推荐能刷出来，账号显示订阅会员徽章。",
                "外面胶囊点开进播放页有过渡动画了，不再重影，小圆封面不再压成一条线。",
                "播放页最下面一排按钮不再发糊，玻璃通透、图标清楚；冷启动不再闪白（删旧版重装才刷新）。",
            ]),
            Section(kind: .improved, items: [
                "全软件液态玻璃更清澈通透，边缘带彩色光晕。",
                "播放页去掉五角星和上下一曲、暂停三键：左右滑封面切歌，点封面暂停，进度条居中。",
                "所有歌单换成大海报铺满，封面最高画质，有动态封面就播动态，头像换成对应头像。",
            ]),
            Section(kind: .added, items: [
                "Apple Music 首页推荐和我的歌单架，和原来五家一样用。",
            ]),
        ]),
        Entry(version: "1.4.5", date: "2026-12-31", sections: [
            Section(kind: .fixed, items: [
                "播放页下方三个按钮不再发糊，玻璃更清澈、图标更清楚。",
                "按钮按下去有反馈了：会轻轻缩小回弹并震一下，不再像没反应。",
            ]),
            Section(kind: .improved, items: [
                "全局色调统一，主页和播放页的胶囊、底栏、按钮都是同一套冷调颜色。",
                "暂停和上一曲、下一曲统一成同款玻璃圆按钮，看着是一家人了。",
                "黑胶唱片中间的海报放大到六成，看得清了，唱纹和唱臂还在。",
            ]),
        ]),
        Entry(version: "1.4.4", date: "2026-12-30", sections: [
            Section(kind: .added, items: [
                "哔哩哔哩、Apple Music 接入：能搜、能播；四个新平台账号登录补齐，和原来五家一样用，布局不变。",
                "进度条新增胶囊唱片：外面小条和里面同款，收藏、拖进度、过渡都一一对应。原七种不变。",
                "公开版和 Google 版合并成一个版本，保留听歌占比，冷启动直接进首页，没有开屏动画。",
            ]),
            Section(kind: .fixed, items: [
                "账号长按错位修好，长按咪咕不再冒出酷我登录；游客平台不显示假登录入口。",
                "播放页下拉关闭不再重影错位；暂停按钮外面的圈去掉了，和上下一曲一致。",
                "锁屏官方动态封面恢复，防串图，低清动态不再挡住清晰版本。",
            ]),
            Section(kind: .improved, items: [
                "黑胶唱片重做，唱纹、反光和唱臂更像真唱片。",
                "底栏改清澈液态玻璃，全局图标色调统一；主页转盘同步四个新平台，布局不变。",
                "全局卡顿优化，转动和动画更跟手。",
            ]),
        ]),
        Entry(version: "1.4.3", date: "2026-12-30", sections: [
            Section(kind: .added, items: [
                "酷我、咪咕游客接入：能搜、能播、能看歌词，也加入跨平台选源；无损验真、码率防虚高。账号登录还没接。",
                "新皮肤：沉浸海报和 CD 盒，设置里选。横屏放着不动会自动变大时钟待机。",
                "封面左右轻滑切歌，拖进度条过副歌会轻轻震一下，AutoMix 换歌前会提前预告下一首。",
            ]),
            Section(kind: .improved, items: [
                "全软件液体玻璃升级：浮窗、胶囊、角标、桌面歌词都换成玻璃材质，播放页冷白配色对齐，进度条没动。",
                "播放页放着不动会自动压暗次要控件；凌晨流光自动变柔和；长歌名会慢慢滚动不再硬截断。",
            ]),
        ]),
        Entry(version: "1.4.2", date: "2026-12-30", sections: [
            Section(kind: .added, items: [
                "音源优先级与开关：官方平台和第三方音源混排，能开关、能拖动排顺序，播放时按这个顺序选源。",
                "优先歌曲原属平台开关：开着先查原属平台，关掉按优先级顺序并发优选。播放页音质浮层里也能直接切换音源。",
            ]),
            Section(kind: .improved, items: [
                "专辑页大封面海报：官方海报铺满上半屏，歌手亲笔签名随原图保留。",
                "专辑页歌手头像补齐：接口没给头像时去歌手页取本人头像，不再灰色占位。",
                "播放页冷调美化：红橙色全去掉，冷白加淡青微光，封面圆角阴影、毛玻璃播放键、音量条和底部图标按新参数排，进度条没动。",
                "设置里调颜色的设置去掉了，播放页配色固定。",
            ]),
        ]),
        Entry(version: "1.4.1", date: "2026-12-29", sections: [
            Section(kind: .fixed, items: [
                "「我的」页背景和主页一致，上面那条横线没了，整体不再偏下。",
                "账号转盘能整圈丝滑转，停下时离正前方最近的平台落到中间，后面头像不压扁。",
            ]),
            Section(kind: .improved, items: [
                "图标换断环版，右侧音符和另外两个应用一样大。",
            ]),
            Section(kind: .added, items: [
            ]),
        ]),
        Entry(version: "1.4.0", date: "2026-12-28", sections: [
            Section(kind: .fixed, items: [
                "点到别的平台的歌自动切换直接播，不再提示先切换平台。",
                "账号头像不再压扁，保持正圆。",
            ]),
            Section(kind: .improved, items: [
                "账号区3D环绕椭圆转盘：拖动跟手、松手吸附、点侧边走最短弧转到中间，角标全留按远近缩放变淡。",
            ]),
        ]),
        Entry(version: "1.3.9", date: "2026-12-28", sections: [
            Section(kind: .fixed, items: [
                "主题色全软件统一：按钮、链接、选中态、设置图标、底栏一起变。",
                "大号小组件去掉切歌暂停点按，保留连续进度条跳转。",
            ]),
            Section(kind: .improved, items: [
                "头像真3D环绕：主账号居中最大，两侧透视转开，外圈不加东西。",
                "动态声波变胶囊频谱，跟真实声音弹簧跳动，暂停平滑收住。",
            ]),
            Section(kind: .added, items: [
                "跨平台自建歌单：各平台歌混着加，自己排序改名删歌。",
                "预加载1到10首可选，仅Wi-Fi默认开，省流量切歌快。",
            ]),
        ]),
        Entry(version: "1.3.8", date: "2026-12-28", sections: [
            Section(kind: .fixed, items: [
                "进度条高潮点和标记点调正：七版圆心都对准轨道中线，不再歪上歪下。",
                "大号小组件修好：连续进度条点哪跳哪，点击不换大海报，封面和歌词不再丢。",
            ]),
            Section(kind: .improved, items: [
                "设置搜索更快更准：拼音首字母、繁体全角、错别字都能找，最对的结果排最前。",
                "大号小组件左点上一曲、右点下一曲、中间暂停，不加图标；去掉时间，下一句小字左移和上一句对齐。",
            ]),
        ]),
        Entry(version: "1.3.7", date: "2026-12-28", sections: [
            Section(kind: .fixed, items: [
                "进度条去掉突兀竖线，融入各主题；小组件歌词同步；封面补齐。",
                "全部歌单总和切账号不变，歌单通用跨平台自动续播，不再让你换平台。",
            ]),
            Section(kind: .added, items: [
                "数据导出与导入：设置、布局、登录和自定义音源可备份恢复。",
            ]),
        ]),
        Entry(version: "1.3.6", date: "2026-12-27", sections: [
            Section(kind: .fixed, items: [
                "进度条跟手拖动：手指拖到哪进度到哪，手指上方显示时间，松手才跳转。",
            ]),
            Section(kind: .improved, items: [
                "我的歌单收进二级菜单：按账号分类好，总和在最前，和收藏的歌单样式一致。",
            ]),
        ]),
        Entry(version: "1.3.5", date: "2026-12-27", sections: [
            Section(kind: .fixed, items: [
                "灵动岛状态对不上修复：播放页正在播，岛上却显示灰色暂停。根因是拖进度、缓冲时临时速度为零被写给系统，岛以为暂停了。现在只认正在播放这个状态，暂停、恢复、切歌马上同步岛上，按钮保持可点。",
                "MV 整层删除：MV 匹配和自带歌词保证不了，很多对不上、没歌词。入口、开关、自动播全删，播放页只显示封面，不再播错的 MV。",
            ]),
            Section(kind: .improved, items: [
                "进度条七版定版：只留鎏金一线、日月星辰，加流体胶囊、动态声波、律动波浪、高潮分段、光晕极光条；选过被删样式的自动回鎏金。",
                "设置搜索更聪明：拼音、首字母、同义词（息屏找锁屏）、打错字都能找到，命中词高亮。",
            ]),
            Section(kind: .added, items: [
                "全部歌单总和：「我的」页顶部把所有平台歌单收在一起，第一张总和卡点开是所有歌合并去重，可播放全部。",
            ]),
        ]),
        Entry(version: "1.3.4", date: "2026-12-27", sections: [
            Section(kind: .fixed, items: [
                "点账号头像不再停歌：以前点首页上面的账号头像切换账号，正在播的歌会停、迷你条消失。现在点头像只是换个账号看，歌照常播；点歌单里的歌播放才接管。",
                "封面不再丢失：以前有些歌本身不带封面，播放页只剩一个音符占位。现在封面自动匹配完整——自己的封面没有或加载失败，就去网易云、QQ 音乐、酷狗找同一首歌的专辑图补上，严格对歌名歌手时长，不串错封面，锁屏封面也一起补。",
                "锁屏海报边缘怪裁、关了开关还自动大海报修复：以前「锁屏大海报」只管没有官方动态的歌，有官方动态的歌照样自动全屏，而且方形封面被满屏填充切掉两边。现在海报规则定版：播放页大海报，锁屏小封面、不自动全屏；官方 MV 只在播放页，锁屏还是封面。旧的裁切缓存也已弃用，不会再冒出来。",
                "点其他账号歌单不再停歌：以前播放中点开别的账号歌单会立刻切账号、歌停了迷你条也消失。现在只是打开看看，歌照常播、迷你条不动；只有真正点里面的歌播放，才切到那个账号播新歌。",
                "「我的」页补上收藏的歌单：和下面的收藏专辑、收藏歌手一样，点标题右边的箭头进二级页看全部收藏歌单。",
            ]),
            Section(kind: .improved, items: [
                "动态封面只剩两层：第一层官方动态封面（锁屏和播放页同一张封面），第二层官方 MV 完整播放（只在播放页）；第三层动态歌词封面已删掉。",
                "小组件不放 MV、样子不变：只把切歌和歌词跟得更准——换平台同编号的歌也能跟上，前奏时下一句歌词不再空白，切歌后歌词封面补齐更快。",
                "「锁屏大海报」开关搬家了：从「车载、耳机与锁屏」挪到设置「播放器界面」›「动态封面」两层开关正下方，标题写清「锁屏自动全屏」，不用再翻着找。",
            ]),
            Section(kind: .added, items: [
                "设置可以搜索了：设置页顶部搜索框输入关键词，就能找到对应设置，点结果直接跳过去，不用一层层翻。",
                "我们改名啦：猫乐正式改名为 Meowlody，Meow 加 Melody，就是喵的旋律。主屏名字和图标都换了新样子，蜷睡的白猫陪着小灰猫听歌；软件里面还是原来的功能，账号、歌单和设置都在，不用重新登录。",
            ]),
        ]),
        Entry(version: "1.3.3", date: "2026-12-27", sections: [
            Section(kind: .fixed, items: [
                "歌变成伴奏修复：以前伴奏版只在专辑名写「伴奏版」会被当原唱选中，现在标题和专辑一起核对，伴奏、消音、无人声版本不再被选中。",
                "全屏歌词不再切字和重影：左边第一个字完整显示，行与行之间不再叠字残影。",
                "画中画歌词按钮修复：以前点了没反应，现在能开歌词小窗，退出软件也能看；开不了会弹窗说明原因。",
                "锁屏不再自动全屏大海报：没有官方动态的歌默认只显示小封面、点封面才展开；喜欢大海报的去设置「播放器界面」›「动态封面」打开「锁屏大海报」开关，官方动态不受影响。",
            ]),
            Section(kind: .improved, items: [
                "进度条去贴图感：光晕融入播放页背景、四边羽化渐隐，不再像一条贴纸贴在上面。",
            ]),
            Section(kind: .added, items: [
                "首页头像新样子：全部账号头像一排，主账号居中更大带红圈，其他左右排，点谁谁到正中间切换账号。",
                "歌单和收藏全显示：创建的歌单、收藏的歌单、收藏的专辑、收藏的歌手都按账号分类显示所有账号的，布局不变。",
                "MV 自动播放：有官方 MV 自动在封面位置播放，不想看点关闭 MV；MV 与歌词进度一致，声音仍是歌曲。",
                "MV 各个平台找：这个账号没有就去网易云、QQ 音乐、酷狗依次找官方 MV，找到就自动播。",
                "MV 来源放宽：不是官方 MV 也行，官方优先，没有官方时其他渠道视频也用，仍严格对歌名歌手、拒绝翻唱现场伴奏教学错版，时长对齐歌词。",
            ]),
        ]),
        Entry(version: "1.3.2", date: "2026-12-27", sections: [
            Section(kind: .fixed, items: [
                "小组件不跟歌再修：以前一首歌要刷新小组件好几次，把系统刷新额度烧光，切歌那次反而被系统丢掉，所以停在上一首。现在一首歌只在切歌时刷一次，歌词和封面到齐后小组件自己补上，不再停在上一首。",
                "拉动歌词进度条后小组件跟不上修复：以前一次拖动要刷新小组件两次，反复拖就把系统刷新额度耗光，后面的刷新被系统丢掉，小组件停在拖动前的歌词。现在一次拖动只刷一次、落点自动校正，连着拖也合并成最后一次，小组件歌词跟着你拖到的位置走。",
                "播放器背景样式改成两张预览卡，流动光影和模糊封面区别一眼看清，点选返回播放页立刻生效；播放页封面右下角新增常驻「MV」入口，点开全屏看完整官方 MV，没有 MV 会明说。",
                "快捷工具箱修复：六张卡标题不再被截断看不见，点哪张进哪张，不再乱跳串页。",
                "进度条去掉后面的深色背景遮罩，不再像贴图，直接融入播放页背景。",
                "「维护与诊断」三项各开二级菜单：灵动岛归属诊断、动态封面最近查找结果、切歌计时点开看完整内容，维护区不再被长文本撑开。",
            ]),
            Section(kind: .improved, items: [
                "小组件大封面填满整个小组件：以前封面四周留一圈深蓝边，现在封面满铺到边、不拉伸变形，歌名和歌词仍在底部看得清；其他小组件样式不变。",
                "设置大标题全部折叠、没有箭头：最上面有说明，点标题展开、再点收起，动效顺滑；大标题、行标题、解释、右侧值各自对齐成列。",
                "设置页只留标题：解释不再摊在每行下面，点标题这一行会磁吸浮起成卡、其他行变淡，解释逐字点亮，再点收起；开关和选择照常在右侧操作。",
                "设置图标统一并优化：歌曲缓存、上限、同步和主题模式这类行标题，前面一律同款蓝色图标块对齐；新加的图标换成一眼能懂的实心版，缓存是托盘存歌、上限是托盘装满、同步是云朵加循环箭头，账号添加/导出/导入也不再是光秃秃的符号。",
            ]),
        ]),
        Entry(version: "1.3.1", date: "2026-12-26", sections: [
            Section(kind: .fixed, items: [
                "这一版发现的问题全改：登录状态更稳、更新下载不挂死、汽水缓存自动清理、合唱歌词常用页左右分列、音源链顺序不再有假选项、CarPlay 说明写清需签名开通。",
                "远程播放不再永久缓冲：开播探活失败会有限重试，实在不行明确报错；死地址不再每秒无限重连。",
                "一个音源脚本卡死不再连累全部音源：卡死的脚本会被隔离并自动换新环境，其他音源照常找歌。",
                "不支持快进的服务器拖动进度不再卡死：改为从头解码快进到你拖的位置。",
                "虹彩琉璃以 1.2.9 为基础恢复优化：细玻璃管虹彩液体，弯月面珍珠头。",
                "全代码自检：坏音频文件不再闪退，设置死开关清理，动态歌词封面可关了。",
                "进度条不律动、拖音量没变化修复：预加载下一首不再抢走律动数据，音量条拖动真正改变音量。",
                "锁屏封面不再上下大片留白：满屏填充居中显示，保持比例不拉伸。",
                "桌面小组件不跟歌修复：切歌瞬间立即刷新，不再等歌词封面到齐，切歌后回桌面锁屏也跟得上。",
                "主题色切换没变化修复：背景主题光、播放按钮、收藏星、音质徽标、音量条和底部入口现在一起变色，一眼可见。",
                "播放器皮肤切换没变化修复：经典大封面、唱机黑胶、卡片三版现在播放页立刻生效，设置里还有小预览图。",
            ]),
            Section(kind: .improved, items: [
                "进度条十一版按特效拉满版落地：双层辉光融入背景，星座连线、彗星拖尾、霓虹脉冲圈、虹彩气泡齐备，跟着真实声音律动，没声音不动。",
            ]),
        ]),
        Entry(version: "1.3.0", date: "2026-12-26", sections: [
            Section(kind: .fixed, items: [
                "左右滑动账号卡片不再停歌：滑动只查看卡片，点卡片才切换账号。",
                "账号卡片滑动顺序修复：连着往一个方向滑会依次看完五张卡再绕回来，不再只在两张卡之间来回。",
                "酷狗畅听VIP不再显示非会员：逐条核对全部权益，哪条在期显示哪条。",
                "进度条真律动：没声音不动、暂停不动，声音来了才随真实节拍动。",
                "进度条十一版长度统一、位置对齐：切换样式不再长短不一、进度头不再串位。",
            ]),
            Section(kind: .improved, items: [
                "高潮点融入每一版：每版都是与自身匹配的标记（水滴、金珠、四芒星、金印、冰晶菱形、珍珠泡等），点按跳副歌不变。",
                "播放到高潮点那一刻出特效：每版都是与自身匹配的迸发效果，拖动和点按跳副歌不会误触发。",
                "进度条十一版高度统一：切换样式长度、高度、位置都不变。",
                "前十版名字美化：镜影流光、繁星点阵、流光织锦、极光轻纱、鎏金一线、漫天星尘、霓虹双轨、墨金千山、冰晶菱光、虹彩琉璃。",
                "第十一版「日月星辰」寓意不变：太阳是进度头带日冕流光，月亮随进度渐盈至满月，银河星云流星齐备，高潮点是日月同辉。",
            ]),
        ]),
        Entry(version: "1.2.9", date: "2026-12-26", sections: [
            Section(kind: .added, items: [
                "进度条十版样式：设置「外观、歌词与交互 › 进度条样式」可切换镜影流光、繁星点阵、流光织锦、极光轻纱、鎏金一线、漫天星尘、霓虹双轨、墨金千山、冰晶菱光、虹彩琉璃（玻璃管虹彩液体、液面随音律晃荡），律动、副歌竖线与拖动进度不变，默认镜影流光。",
                "更新公告：升级后第一次打开会弹出本版更新内容，按修复、优化、新增分类；之后随时可在「设置 › 关于 Meowlody › 本版更新内容」重新查看，检查更新时也会显示新版说明。",
            ]),
            Section(kind: .improved, items: [
                "账号卡片（上一版）：整齐对齐堆叠、不再错开，铺满整个单元行，左右滑动切换账号、不要箭头，右边加了平台大字、专属音波和真实登录/会员信息。",
            ]),
        ]),
        Entry(version: "1.2.8", date: "2026-12-26", sections: [
            Section(kind: .improved, items: [
                "账号卡片改整齐对齐堆叠：不要错开、不要扇形，所有卡片共用同一位置、只显示最上面一张。",
                "左右滑动卡片或点下方指示条切换账号，卡片铺满整个单元行宽度，去掉左右箭头，指示条间距加大防误触。",
                "卡片右边空白加创意：平台大字水印、按账号生成的专属音波、登录状态与会员核验日期等真实信息。",
                "卡面中性底色加品牌色克制点缀，当前账号带「使用中」标记，游客卡登录为胶囊按钮，深浅色分别适配。",
            ]),
        ]),
        Entry(version: "1.2.7", date: "2026-12-25", sections: [
            Section(kind: .improved, items: [
                "切歌再提速：追赶等待、错峰、探活与格式探测全面收紧，下一首预加载和地址预热提前，手动切歌更容易命中已备好的播放器。",
                "设置「维护与诊断」新增「切歌计时」，显示上一首从点按到出声的总耗时与各段耗时。",
            ]),
        ]),
        Entry(version: "1.2.6", date: "2026-12-25", sections: [
            Section(kind: .fixed, items: [
                "小组件切歌跟不上、停在上一首：改为一首歌只刷新一次不再烧系统刷新预算，自然播完小组件自己翻到下一首。",
                "设置里可看小组件今日刷新次数。",
            ]),
        ]),
    ]

    /// Notes for the running version; falls back to the newest entry not
    /// newer than it, so a build whose entry was forgotten still shows the
    /// latest known notes instead of nothing.
    static var current: Entry? {
        let version = ReleaseChecker.currentVersion
        // No fallback to the newest entry: on a build older than every
        // bundled entry that showed a future version's notes as if they
        // were this version's.
        return entries.first { !ReleaseChecker.isNewer($0.version, than: version) }
    }

    static let lastSeenVersionKey = "whatsNew.lastSeenVersion"
}

/// The announcement sheet itself: version header, then 修复 / 优化 / 新增
/// sections with icon badges. Used both for the once-per-update launch
/// presentation and from 关于 Meowlody.
struct WhatsNewView: View {
    let entry: WhatsNew.Entry
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    ForEach(entry.sections) { section in
                        sectionView(section)
                    }
                    Text("完整更新记录见 GitHub 仓库的版本发布页。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("更新公告")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "megaphone.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(
                    LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.72)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .shadow(color: Theme.accent.opacity(0.35), radius: 5, y: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Meowlody \(entry.version)")
                    .font(.title3.bold())
                Text("\(entry.date) · 本版更新内容")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func sectionView(_ section: WhatsNew.Section) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: section.kind.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(
                        LinearGradient(colors: [section.kind.tint, section.kind.tint.opacity(0.72)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                Text(section.kind.rawValue)
                    .font(.headline)
            }
            ForEach(section.items, id: \.self) { item in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(section.kind.tint)
                        .frame(width: 6, height: 6)
                        .padding(.top, 7)
                        .accessibilityHidden(true)
                    Text(item)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Presents the announcement once on the first launch after an update.
///
/// A brand-new install does not get it (the onboarding guide owns that
/// launch; the version is simply marked seen). It also waits for the
/// disclaimer/onboarding and the update sheet so sheets never fight:
/// if either is up, the announcement retries when they finish
/// instead of being silently dropped.
struct WhatsNewPresenter: ViewModifier {
    @AppStorage(WhatsNew.lastSeenVersionKey) private var lastSeenVersion = ""
    @AppStorage("onboarding.completed") private var onboardingCompleted = false
    @AppStorage(Disclaimer.acceptedVersionKey) private var acceptedDisclaimer = 0
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .task { await attempt() }
            // If onboarding/disclaimer blocked the first attempt, retry
            // in the same launch once they finish instead of silently
            // waiting for the next cold start.
            .onChange(of: onboardingCompleted) { _ in Task { await attempt() } }
            .onChange(of: acceptedDisclaimer) { _ in Task { await attempt() } }
            .sheet(isPresented: $isPresented, onDismiss: {
                lastSeenVersion = ReleaseChecker.currentVersion
            }) {
                if let entry = WhatsNew.current {
                    WhatsNewView(entry: entry)
                }
            }
    }

    private func attempt() async {
        guard !CodaPaths.isOfflineUITest, !isPresented else { return }
        let version = ReleaseChecker.currentVersion
        guard lastSeenVersion != version, WhatsNew.current != nil else { return }
        // Fresh install: onboarding has not run yet, so there is no
        // "update" to announce. Mark seen and stay out of its way.
        guard onboardingCompleted || !lastSeenVersion.isEmpty else {
            lastSeenVersion = version
            return
        }
        // Let onboarding / the update sheet go first.
        guard acceptedDisclaimer >= Disclaimer.version else { return }
        #if os(iOS)
        guard !IOSUpdater.shared.showSheet else { return }
        #endif
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard !isPresented, lastSeenVersion != version else { return }
        #if os(iOS)
        guard !IOSUpdater.shared.showSheet else { return }
        #endif
        isPresented = true
    }
}
