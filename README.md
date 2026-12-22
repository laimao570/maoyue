<p align="center">
  <img src="docs/assets/icon.png" width="128" alt="tin一下 图标">
</p>

<h1 align="center">tin一下</h1>

<h3 align="center">好的音乐，没有“围墙”</h3>

<p align="center">面向 Mac、iPhone 与 iPad 的原生 SwiftUI 音乐客户端，基于 Heartbeat 修改，封面会动、锁屏也会动。</p>

<p align="center">
  macOS 15+ · iOS / iPadOS 16+ · 开源免费
</p>

<p align="center">
  <img src="docs/assets/screenshots/mac/player.jpg" width="88%" alt="Mac 正在播放：同步歌词与流动背景">
</p>

<p align="center">
  <img src="docs/assets/screenshots/ios/bigcover-1.jpg" width="19%" alt="正在播放：果实">
  <img src="docs/assets/screenshots/ios/bigcover-2.jpg" width="19%" alt="正在播放：WILDFLOWER">
  <img src="docs/assets/screenshots/ios/bigcover-4.jpg" width="19%" alt="正在播放：海浪">
  <img src="docs/assets/screenshots/ios/bigcover-6.jpg" width="19%" alt="正在播放：阿司匹林">
  <img src="docs/assets/screenshots/ios/bigcover-11.jpg" width="19%" alt="正在播放：Havana">
</p>

---

## 所有曲库，一个入口。

网易云音乐、QQ 音乐、酷狗音乐、汽水音乐、波点音乐，在同一个界面里搜索、收藏、播放，不必在五个 App 之间来回跳转。

扫码或导入凭证即可登录。所有平台的账号并排陈列，在线状态与会员身份一目了然，轻点即可切换。登录数据可一键导出到剪贴板，换一台设备再导入，无需重新扫码。

<p align="center">
  <img src="docs/assets/screenshots/ios/home.jpg" width="19%" alt="网易云音乐首页">
  <img src="docs/assets/screenshots/ios/home-qq.jpg" width="19%" alt="QQ 音乐首页">
  <img src="docs/assets/screenshots/ios/home-kugou.jpg" width="19%" alt="酷狗音乐首页">
  <img src="docs/assets/screenshots/ios/home-qishui.jpg" width="19%" alt="汽水音乐首页">
  <img src="docs/assets/screenshots/ios/home-bodian.jpg" width="19%" alt="波点音乐首页">
</p>
<p align="center"><sub>网易云音乐 · QQ 音乐 · 酷狗音乐 · 汽水音乐 · 波点音乐</sub></p>

## 每张封面，都是一种颜色。

正在播放页从专辑封面取色，背景随旋律缓缓流动。冷调的深海、暖调的落日、黑白的森林，每首歌都有自己的房间。

<p align="center">
  <img src="docs/assets/screenshots/ios/bigcover-3.jpg" width="23%" alt="正在播放：爱人">
  <img src="docs/assets/screenshots/ios/bigcover-5.jpg" width="23%" alt="正在播放：太聪明">
  <img src="docs/assets/screenshots/ios/bigcover-7.jpg" width="23%" alt="正在播放：浴室">
  <img src="docs/assets/screenshots/ios/bigcover-8.jpg" width="23%" alt="正在播放：总有一天你会出现在我身边">
</p>
<p align="center">
  <img src="docs/assets/screenshots/ios/bigcover-9.jpg" width="23%" alt="正在播放：不称职的天才">
  <img src="docs/assets/screenshots/ios/bigcover-10.jpg" width="23%" alt="正在播放：暴风雨">
  <img src="docs/assets/screenshots/ios/bigcover-12.jpg" width="23%" alt="正在播放：Cruel Summer">
  <img src="docs/assets/screenshots/ios/bigcover-13.jpg" width="23%" alt="正在播放：exile">
</p>
<p align="center">
  <img src="docs/assets/screenshots/ios/player-4.jpg" width="23%" alt="正在播放：还在流浪">
  <img src="docs/assets/screenshots/ios/player-5.jpg" width="23%" alt="正在播放：我不难过">
  <img src="docs/assets/screenshots/ios/player-7.jpg" width="23%" alt="正在播放：スパークル">
  <img src="docs/assets/screenshots/ios/player-14.jpg" width="23%" alt="正在播放：我想念">
</p>
<p align="center"><sub>封面取色的正在播放页</sub></p>

## 封面，真的动起来。

tin一下 在静态封面之上加了真动态封面：按歌曲、歌手与专辑匹配 Apple Music 风格的动态封面，封面里的元素本身在动，播放页全屏播放，而不是把静态图片放大平移。

- **播放页动态封面**：有匹配到的歌曲，正在播放页直接全屏播放动态封面。
- **锁屏动态封面**：iOS 26 起，动态封面同步到锁屏与「正在播放」，锁屏上封面也会动；低版本系统自动回退静态封面。
- **MV 高光循环**：没有真动态封面的歌曲，自动找它的 MV（网易云 MV / QQ 音乐 MV 搜索），截取 8–12 秒高光片段静音无缝循环，3:4 裁切并缓存到本机，播放页与锁屏都可播放；设置中有独立开关，默认开启。
- **空间场景兜底**：没有真动态封面的歌曲，可用设备端空间场景让静态封面带轻微景深层次，播放页与锁屏同样生效。
- **优先级**：真动态封面 > 空间场景 > MV 高光循环 > 静态封面，可在设置中开关。

## 歌词，随音乐一起流动。

逐行同步，也可逐字同步。翻译就在原文下方，日语歌曲附带罗马音与假名注音。歌词来源在多个平台间自动优选，只留下正文，不再被作词、作曲、版权声明打断。

<p align="center">
  <img src="docs/assets/screenshots/ios/lyrics-6.jpg" width="23%" alt="逐字歌词：我想念">
  <img src="docs/assets/screenshots/ios/lyrics-7.jpg" width="23%" alt="逐字歌词：绅士">
  <img src="docs/assets/screenshots/ios/lyrics-4.jpg" width="23%" alt="逐字歌词：季候风">
  <img src="docs/assets/screenshots/ios/comments.jpg" width="23%" alt="歌曲评论">
</p>
<p align="center"><sub>歌词 · 评论</sub></p>

## 发现，从每天开始。

每日推荐、私人雷达、精选歌单、排行榜。单曲、歌手、专辑、歌单，一次搜索全部呈现。

<p align="center">
  <img src="docs/assets/screenshots/ios/featured.jpg" width="23%" alt="精选：歌单与排行榜">
  <img src="docs/assets/screenshots/ios/search.jpg" width="23%" alt="搜索：歌手的单曲">
  <img src="docs/assets/screenshots/ios/artist-3.jpg" width="23%" alt="歌手页：王菲">
  <img src="docs/assets/screenshots/ios/artist-5.jpg" width="23%" alt="歌手页：赵雷">
</p>
<p align="center"><sub>精选 · 搜索 · 歌手</sub></p>

## 专辑与歌单，各有各的样子。

页面底色同样取自封面，深色专辑沉静，浅色专辑明亮。封面、曲目数、时长与发行日期安放在同一处，一键播放或收藏。

<p align="center">
  <img src="docs/assets/screenshots/ios/album-3.jpg" width="23%" alt="专辑：11月的萧邦">
  <img src="docs/assets/screenshots/ios/album-5.jpg" width="23%" alt="专辑：魔杰座">
  <img src="docs/assets/screenshots/ios/album-7.jpg" width="23%" alt="专辑：ヨスガノソラ">
  <img src="docs/assets/screenshots/ios/album-12.jpg" width="23%" alt="专辑：君の名は。">
</p>
<p align="center">
  <img src="docs/assets/screenshots/ios/album-10.jpg" width="23%" alt="专辑：未完成">
  <img src="docs/assets/screenshots/ios/album-13.jpg" width="23%" alt="专辑：初。爱">
  <img src="docs/assets/screenshots/ios/album-16.jpg" width="23%" alt="专辑：署前街少年">
  <img src="docs/assets/screenshots/ios/album-17.jpg" width="23%" alt="专辑：绅士">
</p>
<p align="center"><sub>专辑</sub></p>

---

## 每块屏幕，都是原生体验。

一套 SwiftUI 界面，随窗口大小、设备尺寸与横竖屏自然适配。

### iPhone

握在手里刚刚好。喜欢的音乐、创建与收藏的歌单、最近播放、下载与云盘，都在你的资料库里。迷你播放条轻点即放大为正在播放页；横过来，页面一分为二：左边是封面，右边是歌词。

<p align="center">
  <img src="docs/assets/screenshots/ios/lyrics.jpg" width="18%" alt="正在播放：歌词">
  <img src="docs/assets/screenshots/ios/landscape-player.jpg" width="64%" alt="横屏正在播放与同步歌词">
</p>
<p align="center"><sub>iOS 16 正在播放</sub></p>

### iPad

侧边栏收纳平台、资料库与歌单，悬浮迷你播放条始终触手可及。横屏时，推荐货架横向舒展，探索页按分类陈列歌单，正在播放与歌词或评论并排而立。

<p align="center">
  <img src="docs/assets/screenshots/ipad/home.jpg" width="48%" alt="横屏推荐与侧边栏">
  <img src="docs/assets/screenshots/ipad/explore.jpg" width="48%" alt="探索：搜索与分类歌单">
</p>
<p align="center">
  <img src="docs/assets/screenshots/ipad/player.jpg" width="48%" alt="横屏正在播放与同步歌词">
  <img src="docs/assets/screenshots/ipad/comments.jpg" width="48%" alt="横屏正在播放与歌曲评论">
</p>
<p align="center">
  <img src="docs/assets/screenshots/ipad/playlist.jpg" width="48%" alt="歌单页双列歌曲">
  <img src="docs/assets/screenshots/ipad/artist.jpg" width="48%" alt="歌手页与热门单曲">
</p>
<p align="center"><sub>iPadOS 26 · 推荐 · 探索 · 正在播放 · 评论 · 歌单 · 歌手</sub></p>

### Mac

为桌面而生的大画布。侧边栏一目了然，悬浮播放条安静地停在底部，点开即放大为全屏播放页，把歌词变成整面墙的风景。

<p align="center">
  <img src="docs/assets/screenshots/mac/home.jpg" width="48%" alt="Mac 推荐页与侧边栏、悬浮播放条">
  <img src="docs/assets/screenshots/mac/explore.jpg" width="48%" alt="Mac 探索页">
</p>
<p align="center">
  <img src="docs/assets/screenshots/mac/lyrics.jpg" width="48%" alt="Mac 正在播放与同步歌词">
  <img src="docs/assets/screenshots/mac/comments.jpg" width="48%" alt="Mac 正在播放与歌曲评论">
</p>
<p align="center">
  <img src="docs/assets/screenshots/mac/album.jpg" width="48%" alt="Mac 专辑页">
  <img src="docs/assets/screenshots/mac/artist.jpg" width="48%" alt="Mac 歌手页">
</p>
<p align="center"><sub>macOS · 推荐 · 探索 · 正在播放 · 评论 · 专辑 · 歌手</sub></p>

## 还有更多内容等你探索

## 下载

前往 [Releases](https://github.com/laimao570/tin-yixia/releases) 获取最新版本，更新内容见 [CHANGELOG](CHANGELOG.md)。

- **Mac**（macOS 15+）：下载 `tin-yixia-<版本>.zip`，解压得到 `tin一下.app` 并拖到「应用程序」。使用 ad-hoc 签名，未经公证，首次打开需在「系统设置 › 隐私与安全性」中点「仍要打开」。
- **iPhone / iPad**（iOS / iPadOS 16+）：下载未签名 IPA `tin-yixia-<版本>-unsigned.ipa`，用 AltStore、SideStore 或其他适用的侧载签名工具以自己的 Apple ID 签名安装。也可以把 AltStore 源 `https://github.com/laimao570/tin-yixia/releases/latest/download/altstore.json` 添加到 AltStore / SideStore，之后在源里直接更新。锁屏动态封面需要 iOS 26 或更高版本。

## 站在开源的肩膀上

tin一下 基于 [Heartbeat](https://github.com/5suodiaowei/Heartbeat) 修改，保留其全部功能，并新增真动态封面、锁屏动态封面、MV 高光循环与空间场景兜底；图标改为蓝色（#1A6EE0 底、白音符），图案不变。

以下开源仓库让 Heartbeat 与 tin一下 成为可能；方式为「参考」的仓库仅作为接口协议或视觉参考，未复制源码：


| 仓库                                                                                                                                                                                                                                                        | 在 tin一下 中的作用                        | 方式 |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------- | ------ |
| [Wow-CaiCai/Coda](https://github.com/Wow-CaiCai/Coda) | Heartbeat 的上游基底；动态封面按歌曲/歌手/专辑匹配的思路 | 参考 |
| [missuo/kumone](https://github.com/missuo/kumone)                                                                                                                                                                                                           | 上游项目                                | 使用 |
| [youshen2/MeloX](https://github.com/youshen2/MeloX)                                                                                                                                                                                                         | 逐字歌词解析、同步与滚动动效            | 使用 |
| [dimitris-c/AudioStreaming](https://github.com/dimitris-c/AudioStreaming)                                                                                                                                                                                   | iOS 流式播放                            | 使用 |
| [XIaodou0416/Beans-Music](https://github.com/XIaodou0416/Beans-Music)                                                                                                                                                                                       | QQ 音乐、酷狗音乐接口与登录             | 使用 |
| [WXRIW/Lyricify-Lyrics-Helper](https://github.com/WXRIW/Lyricify-Lyrics-Helper)                                                                                                                                                                             | 多平台歌词获取与 KRC 解码               | 使用 |
| [guowenye/qishui-api](https://github.com/guowenye/qishui-api) · [sodahub-org/libresoda](https://github.com/sodahub-org/libresoda) · [sodahub-org/sodam](https://github.com/sodahub-org/sodam)                                                             | 汽水音乐接口、播放与音频解密            | 使用 |
| [Mintcolour/bodian-music-api](https://github.com/Mintcolour/bodian-music-api) · [chthollyphile/folia-major](https://github.com/chthollyphile/folia-major) · [ldm0715/bowen_music](https://github.com/ldm0715/bowen_music) | 波点音乐接口、扫码登录、首页模块与逐字歌词解码 | 使用 |
| [yakult-green-tea/qq-music-api](https://github.com/yakult-green-tea/qq-music-api) · [jixunmoe/qmweb-sign](https://github.com/jixunmoe/qmweb-sign)                                                                                                          | QQ 音乐收藏操作与请求签名               | 使用 |
| [NeteaseCloudMusicApiEnhanced/api-enhanced](https://github.com/NeteaseCloudMusicApiEnhanced/api-enhanced)                                                                                                                                                   | 网易云音乐听歌记录上报                  | 使用 |
| [lucide-icons/lucide](https://github.com/lucide-icons/lucide)                                                                                                                                                                                               | 一些界面图标                            | 使用 |
| [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle)                                                                                                                                                                                       | macOS 自动更新                          | 使用 |
| [MakcRe/KuGouMusicApi](https://github.com/MakcRe/KuGouMusicApi) · [moli-lihuashi/Mineradio-Vision](https://github.com/moli-lihuashi/Mineradio-Vision) · [1970905901/kgka_Music_hl](https://github.com/1970905901/kgka_Music_hl)                           | 酷狗歌单、云盘、听歌历史与会员接口      | 参考 |
| [jsososo/QQMusicApi](https://github.com/jsososo/QQMusicApi) · [Yyyangshenghao/simple-music](https://github.com/Yyyangshenghao/simple-music) · [GitHub-ZC/wp_MusicApi](https://github.com/GitHub-ZC/wp_MusicApi)                                           | QQ 音乐歌单、歌手、专辑、搜索与播放接口 | 参考 |
| [MeoProject/lx-music-api-server](https://github.com/MeoProject/lx-music-api-server) · [chongya369/qqmusic-api-py](https://github.com/chongya369/qqmusic-api-py)                                                                                            | QQ 音乐会员身份                         | 参考 |
| [XxHuberrr/Mineradio-paused](https://github.com/XxHuberrr/Mineradio-paused) · [zihe114514/qishui-reverse-report](https://github.com/zihe114514/qishui-reverse-report) · [Px-asen/Twilight-Echo-plugins](https://github.com/Px-asen/Twilight-Echo-plugins) | 汽水音乐登录与二次验证流程              | 参考 |
| [guohuiyuan/music-lib](https://github.com/guohuiyuan/music-lib)                                                                                                                                                                                             | libresoda 的原始实现                    | 参考 |
| [jayfunc/BetterLyrics](https://github.com/jayfunc/BetterLyrics)                                                                                                                                                                                             | 流光背景与歌词高亮的视觉参考            | 参考 |
| [FFmpeg/FFmpeg](https://github.com/FFmpeg/FFmpeg)                                                                                                                                                                                                           | MP4 重排思路                            | 参考 |
| [pdone/lx-music-source](https://github.com/pdone/lx-music-source)                                                                                                                                                                                           | 洛雪音源解析接口                        | 参考 |
| [lyswhut/lx-music-mobile](https://github.com/lyswhut/lx-music-mobile)                                                                                                                                                                                       | 自定义音源脚本协议                       | 参考 |
| [jiajia2222/Moumusic](https://github.com/jiajia2222/Moumusic)                                                                                                                                                                                               | 自定义音源导入与 JavaScriptCore 承载      | 参考 |

tin一下 以 [AGPL-3.0-or-later](LICENSE) 发布；部分改编文件保留原许可证，并在文件头以 `SPDX-License-Identifier` 标明。
