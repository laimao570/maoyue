# 猫乐 项目说明

猫乐 是基于 Heartbeat 二次开发的原生 SwiftUI 音乐客户端（macOS 15+ / iOS、iPadOS 16+），保留 Heartbeat 全部功能（网易云音乐、QQ 音乐、酷狗音乐、汽水音乐、波点音乐五平台聚合、同步歌词、流光背景等），新增官方动态封面、锁屏动态封面（iOS 26+）、官方 MV 完整播放与封面歌词（锁屏就两层：第一官方动态 Apple→网易云→QQ，第二原封面虚化暗化铺开加 Apple Music 式歌词列浮层（当前句大字高亮、前后句小字变暗、整列上滚，译文小字跟在原文下方，翻译开关控制）；官方 MV 完整播放只在播放页，锁屏不挂 MV）。许可证 AGPL-3.0-or-later，上游与第三方致谢见 README，LICENSE / COPYING / ThirdPartyNotices 不得删除。

## 身份（唯一来源：Config/AppIdentity.xcconfig）

- 显示名：猫乐（`CODA_APP_NAME`；iOS 经 `INFOPLIST_KEY_CFBundleDisplayName` 注入，Mac 由 `Scripts/build-app.sh` 写入 Info.plist）
- Bundle ID：`com.maoyue.app`（开发版 `com.maoyue.app.dev`）
- 仓库：`laimao570/maoyue`；开发者名：`laimao570`
- 图标：#1A6EE0 底、白音符（原 Heartbeat 图案重着色，图案不变）
- 内部代码名保留不改：Coda / CodaCore、SwiftPM product `Heartbeat`、iOS target / scheme / 工程名 `Heartbeat`、IPA 内 `.app` 文件名 `Heartbeat.app`。这些是内部标识，不影响显示名与包名，不要为改名大面积重构。

## 版本与发布

- 版本序列从 1.0.0 起；构建号由版本号派生（1.0.0 = build 1，公式见 `.github/workflows/release.yml`），不用提交数。
- 推送 `v*` 标签触发发布流水线（macos-26）：Mac 包 `maoyue-<版本>.zip`（内含 `猫乐.app`，ad-hoc 签名，除非配置了 Developer ID 凭据）、未签名 IPA `maoyue-<版本>-unsigned.ipa`、AltStore 源 `altstore.json`；Release 标题「maoyue <版本>」（GitHub 标题用拼音，其他地方用汉字「猫乐」）。资产文件名一律 ASCII 前缀 `maoyue`，不用中文资产名。
- 发布前在 CHANGELOG.md 顶部写好对应版本段落（`## <版本> - <日期>`），流水线从中提取发行说明；CHANGELOG 下半部是上游 Heartbeat 的历史记录，版本号与 猫乐 无关，不要改动。
- Sparkle 自动更新与 Developer ID 签名/公证均为可选：凭据不配置则不启用，配置一半会报错。私钥、证书、密码不得提交到源码；本机签名团队与设备 UDID 只放未提交的 `.env.local`（格式见 `.env.example`）。
- 只保留最新版本在发布面上；新版本发布后删除旧 Release。

## 约定

- 真实数据、官方或平台接口优先，不造假；做不到的功能如实说明。
- 改动先预览、确认后再推送编译；发布后核对 IPA 与直达下载链接。
- 不改动其他项目；上游版权与第三方许可文本保留。
