<p align="center">
  <img src="docs/assets/meowlody-full-1024.png" width="360" alt="Meowlody">
</p>

<h1 align="center">Meowlody</h1>

<h3 align="center">好的音乐，没有“围墙”</h3>

<p align="center">Meowlody，喵的旋律。Meow 是小猫的叫声，Melody 是旋律——把两个词拼在一起，就是一只爱听歌的猫，把喜欢的歌都收进爪心里，陪你一首一首慢慢听。</p>

<p align="center">面向 Mac、iPhone 与 iPad 的原生 SwiftUI 音乐客户端，基于 Heartbeat 二次开发，封面会动、锁屏也会动。

> 界面截图待 Meowlody 实机更新（原上游截图已移除）。</p>

<p align="center">
  macOS 15+ · iOS / iPadOS 16+ · 开源免费
</p>



---

## 所有曲库，一个入口。

网易云音乐、QQ 音乐、酷狗音乐、汽水音乐、波点音乐，在同一个界面里搜索、收藏、播放，不必在五个 App 之间来回跳转。

扫码或导入凭证即可登录。所有平台的账号并排陈列，在线状态与会员身份一目了然，轻点即可切换。登录数据可一键导出到剪贴板，换一台设备再导入，无需重新扫码。

<p align="center"><sub>网易云音乐 · QQ 音乐 · 酷狗音乐 · 汽水音乐 · 波点音乐</sub></p>

## 每张封面，都是一种颜色。

正在播放页从专辑封面取色，背景随旋律缓缓流动。冷调的深海、暖调的落日、黑白的森林，每首歌都有自己的房间。


## 封面，真的动起来。

Meowlody 在静态封面之上加了真动态封面：按歌曲、歌手与专辑匹配 Apple Music 风格的动态封面，封面里的元素本身在动，播放页全屏播放，而不是把静态图片放大平移。

- **播放页动态封面**：有匹配到的歌曲，正在播放页直接全屏播放动态封面。
- **锁屏动态封面**：iOS 26 起，动态封面同步到锁屏与「正在播放」，锁屏上封面也会动；低版本系统自动回退静态封面。
- **官方 MV 完整播放**：没有官方动态封面的歌曲，播放页静音完整播放官方 MV（网易云 MV / QQ 音乐 MV）并与歌曲进度同步，点按全屏可开声；锁屏只能挂 MV 高光段。
- **动态歌词封面**：前两层都没有时，封面虚化背景加当前歌词大字逐字亮起，播放页与锁屏都会动。
- **优先级**：就这三层——第一官方动态封面（Apple Music → 网易云 Live Cover → QQ音乐），第二官方 MV 完整播放，第三动态歌词封面，可在设置中分别开关。

## 歌词，随音乐一起流动。

逐行同步，也可逐字同步。翻译就在原文下方，日语歌曲附带罗马音与假名注音。歌词来源在多个平台间自动优选，只留下正文，不再被作词、作曲、版权声明打断。


## 发现，从每天开始。

每日推荐、私人雷达、精选歌单、排行榜。单曲、歌手、专辑、歌单，一次搜索全部呈现。

<p align="center"><sub>精选 · 搜索 · 歌手</sub></p>

## 专辑与歌单，各有各的样子。

页面底色同样取自封面，深色专辑沉静，浅色专辑明亮。封面、曲目数、时长与发行日期安放在同一处，一键播放或收藏。

<p align="center"><sub>专辑</sub></p>

---

## 每块屏幕，都是原生体验。

一套 SwiftUI 界面，随窗口大小、设备尺寸与横竖屏自然适配。

### iPhone

握在手里刚刚好。喜欢的音乐、创建与收藏的歌单、最近播放、下载与云盘，都在你的资料库里。迷你播放条轻点即放大为正在播放页；横过来，页面一分为二：左边是封面，右边是歌词。

<p align="center"><sub>iOS 16 正在播放</sub></p>

### iPad

侧边栏收纳平台、资料库与歌单，悬浮迷你播放条始终触手可及。横屏时，推荐货架横向舒展，探索页按分类陈列歌单，正在播放与歌词或评论并排而立。

<p align="center"><sub>iPadOS 26 · 推荐 · 探索 · 正在播放 · 评论 · 歌单 · 歌手</sub></p>

### Mac

为桌面而生的大画布。侧边栏一目了然，悬浮播放条安静地停在底部，点开即放大为全屏播放页，把歌词变成整面墙的风景。

<p align="center"><sub>macOS · 推荐 · 探索 · 正在播放 · 评论 · 专辑 · 歌手</sub></p>

## 还有更多内容等你探索

- **小组件**：主屏与锁屏「Meowlody正在播放」，封面、歌名与当前歌词（未签名重签后 App Group 可能被移除，此时显示占位，设置页注明状态）。
- **听歌报告**：周 / 月 / 年真实收听汇总与收听热力图，记录只存本机。
- **Cover Flow**：立体封面墙，滑动浏览、点按播放。
- **本地与服务器**：导入本地音频；WebDAV 服务器（NAS / 支持 WebDAV 的网盘）浏览加入曲库。无公开接口的网盘未接入。
- **皮肤与主题**：经典大封面 / 唱机黑胶 / 卡片，七种主题色，桌面图标可换主题底色。
- **音源节点测速**：对自定义音源脚本引用的节点真实请求计时。
- **一键更新与接力**：巨魔自动安装新版（否则下载 IPA 导入签名工具）；iCloud 同步开启后跨设备接续播放。

## 下载

前往 [Releases](https://github.com/laimao570/meowlody/releases) 获取最新版本，更新内容见 [CHANGELOG](CHANGELOG.md)。

- **Mac**（macOS 15+）：下载 `meowlody-<版本>.zip`，解压得到 `Meowlody.app` 并拖到「应用程序」。使用 ad-hoc 签名，未经公证，首次打开需在「系统设置 › 隐私与安全性」中点「仍要打开」。
- **iPhone / iPad**（iOS / iPadOS 16+）：下载未签名 IPA `meowlody-<版本>-unsigned.ipa`，用 AltStore、SideStore 或其他适用的侧载签名工具以自己的 Apple ID 签名安装。也可以把 AltStore 源 `https://github.com/laimao570/meowlody/releases/latest/download/altstore.json` 添加到 AltStore / SideStore，之后在源里直接更新。锁屏动态封面需要 iOS 26 或更高版本。

## 站在开源的肩膀上

Meowlody 基于 [Heartbeat](https://github.com/5suodiaowei/Heartbeat) 二次开发，保留其全部功能，并新增官方动态封面（Apple Music / 网易云 / QQ音乐）、锁屏动态封面、官方 MV 完整播放与动态歌词封面；图标改为蓝色（#1A6EE0 底、白音符），图案不变。

以下开源仓库让 Heartbeat 与 Meowlody 成为可能；方式为「借鉴」的仓库仅作为接口协议或视觉借鉴，未复制源码：


| 仓库                                                                                                                                                                                                                                                        | 在 Meowlody 中的作用                        | 方式 |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------- | ------ |
| [Wow-CaiCai/Coda](https://github.com/Wow-CaiCai/Coda) | Heartbeat 的上游基底；动态封面按歌曲/歌手/专辑匹配的思路 | 借鉴 |
| [missuo/kumone](https://github.com/missuo/kumone)                                                                                                                                                                                                           | 上游项目                                | 二次开发 |
| [youshen2/MeloX](https://github.com/youshen2/MeloX)                                                                                                                                                                                                         | 逐字歌词解析、同步与滚动动效；罗马音/假名歌词副行的思路（借鉴，未复制该部分源码） | 二次开发 |
| [dimitris-c/AudioStreaming](https://github.com/dimitris-c/AudioStreaming)                                                                                                                                                                                   | iOS 流式播放                            | 二次开发 |
| [XIaodou0416/Beans-Music](https://github.com/XIaodou0416/Beans-Music)                                                                                                                                                                                       | QQ 音乐、酷狗音乐接口与登录             | 二次开发 |
| [WXRIW/Lyricify-Lyrics-Helper](https://github.com/WXRIW/Lyricify-Lyrics-Helper)                                                                                                                                                                             | 多平台歌词获取与 KRC 解码               | 二次开发 |
| [guowenye/qishui-api](https://github.com/guowenye/qishui-api) · [sodahub-org/libresoda](https://github.com/sodahub-org/libresoda) · [sodahub-org/sodam](https://github.com/sodahub-org/sodam)                                                             | 汽水音乐接口、播放与音频解密            | 二次开发 |
| [Mintcolour/bodian-music-api](https://github.com/Mintcolour/bodian-music-api) · [chthollyphile/folia-major](https://github.com/chthollyphile/folia-major) · [ldm0715/bowen_music](https://github.com/ldm0715/bowen_music) | 波点音乐接口、扫码登录、首页模块与逐字歌词解码 | 二次开发 |
| [yakult-green-tea/qq-music-api](https://github.com/yakult-green-tea/qq-music-api) · [jixunmoe/qmweb-sign](https://github.com/jixunmoe/qmweb-sign)                                                                                                          | QQ 音乐收藏操作与请求签名               | 二次开发 |
| [NeteaseCloudMusicApiEnhanced/api-enhanced](https://github.com/NeteaseCloudMusicApiEnhanced/api-enhanced)                                                                                                                                                   | 网易云音乐听歌记录上报                  | 二次开发 |
| [lucide-icons/lucide](https://github.com/lucide-icons/lucide)                                                                                                                                                                                               | 一些界面图标                            | 二次开发 |
| [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle)                                                                                                                                                                                       | macOS 自动更新                          | 二次开发 |
| [MakcRe/KuGouMusicApi](https://github.com/MakcRe/KuGouMusicApi) · [moli-lihuashi/Mineradio-Vision](https://github.com/moli-lihuashi/Mineradio-Vision) · [1970905901/kgka_Music_hl](https://github.com/1970905901/kgka_Music_hl)                           | 酷狗歌单、云盘、听歌历史与会员接口      | 借鉴 |
| [jsososo/QQMusicApi](https://github.com/jsososo/QQMusicApi) · [Yyyangshenghao/simple-music](https://github.com/Yyyangshenghao/simple-music) · [GitHub-ZC/wp_MusicApi](https://github.com/GitHub-ZC/wp_MusicApi)                                           | QQ 音乐歌单、歌手、专辑、搜索与播放接口 | 借鉴 |
| [MeoProject/lx-music-api-server](https://github.com/MeoProject/lx-music-api-server) · [chongya369/qqmusic-api-py](https://github.com/chongya369/qqmusic-api-py)                                                                                            | QQ 音乐会员身份                         | 借鉴 |
| [XxHuberrr/Mineradio-paused](https://github.com/XxHuberrr/Mineradio-paused) · [zihe114514/qishui-reverse-report](https://github.com/zihe114514/qishui-reverse-report) · [Px-asen/Twilight-Echo-plugins](https://github.com/Px-asen/Twilight-Echo-plugins) | 汽水音乐登录与二次验证流程              | 借鉴 |
| [guohuiyuan/music-lib](https://github.com/guohuiyuan/music-lib)                                                                                                                                                                                             | libresoda 的原始实现                    | 借鉴 |
| [jayfunc/BetterLyrics](https://github.com/jayfunc/BetterLyrics)                                                                                                                                                                                             | 流光背景与歌词高亮的视觉参考            | 借鉴 |
| [FFmpeg/FFmpeg](https://github.com/FFmpeg/FFmpeg)                                                                                                                                                                                                           | MP4 重排思路                            | 借鉴 |
| [pdone/lx-music-source](https://github.com/pdone/lx-music-source)                                                                                                                                                                                           | 洛雪音源解析接口                        | 借鉴 |
| [lyswhut/lx-music-mobile](https://github.com/lyswhut/lx-music-mobile)                                                                                                                                                                                       | 自定义音源脚本协议                       | 借鉴 |
| [lyswhut/lx-music-desktop](https://github.com/lyswhut/lx-music-desktop) | 自定义音源桌面协议（utils.zlib、浏览器式全局对象兼容） | 借鉴 |
| [maotoumao/MusicFree](https://github.com/maotoumao/MusicFree) | 插件导入与运行环境差异处理（URL 等全局对象兼容，未复制源码） | 借鉴 |
| [Yudaotor/lyrimuse](https://github.com/Yudaotor/lyrimuse) | 网易云 Live Cover 与 QQ 音乐动态封面的接口思路（Swift 重写，未复制源码） | 借鉴 |
| [jiajia2222/Moumusic](https://github.com/jiajia2222/Moumusic) | 自定义音源导入与 JavaScriptCore 承载 | 借鉴 |
| Heartbeat | Meowlody的基底，保留其全部功能 | 二次开发 |
| Neiro | 听歌报告与小组件的思路 | 借鉴 |
| Aloha | 皮肤主题与 Cover Flow 的思路 | 借鉴 |
| [mihua17/Coda](https://github.com/mihua17/Coda) | 锁屏系统卡歌手行显示当前歌词句的思路（未复制源码） | 借鉴 |
| [zhay1/Coda-Public](https://github.com/zhay1/Coda-Public) | 切换音质用快捷浮层的操作体验（未复制源码） | 借鉴 |
| Musify | 睡眠定时渐弱停播的思路（未复制源码） | 借鉴 |
| [amll-dev/amll-ttml-db](https://github.com/amll-dev/amll-ttml-db) | AMLL 社区逐词歌词数据（CC0，只取 TTML，按歌曲 ID 匹配，AMLL Hub 搜索兜底） | 借鉴 |
| [6xingyv/accompanist-lyrics-ui](https://github.com/6xingyv/accompanist-lyrics-ui) | 歌词扫光渐变、伴唱显形、间奏呼吸点等视觉行为（Apache-2.0，未复制源码） | 借鉴 |
| [cwuom/NeriPlayer](https://github.com/cwuom/NeriPlayer) | 歌词来源默认偏移与按平台缓存偏移的行为（GPL，只学行为、独立实现，未复制源码） | 借鉴 |
| Spotube | 交叉淡化与响度均衡的思路（未复制源码） | 借鉴 |
| MeiloX | 底栏滚动收缩的阈值参数（可滚动范围、累计位移、预收缩提示；GPL，只学参数，未复制源码） | 借鉴 |
| Zoomable | 封面捏合偷看松手弹回、双击缩放的交互（Apache-2.0，独立实现，未复制源码） | 借鉴 |
| Reorderable | 队列长按拖动排序、过中心线换位与边缘自动滚动的交互（Apache-2.0，独立实现，未复制源码） | 借鉴 |

Meowlody 以 [AGPL-3.0-or-later](LICENSE) 发布；部分改编文件保留原许可证，并在文件头以 `SPDX-License-Identifier` 标明。
