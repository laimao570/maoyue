# Meowlody iOS / iPadOS（内部工程名仍为 Heartbeat）

支持 iOS/iPadOS 16+；使用 Xcode 打开 `Heartbeat.xcworkspace`，选择 `Heartbeat` Scheme。

iPhone 和 iPad 共用 `Sources/iOS&iPadOS/HeartbeatApp.swift` 作为 App 入口，同目录的 `Config/` 存放两端的构建设置、权限和 `Info.plist`。应用直接依赖根 Swift 包提供的 `CodaCore`，主要功能位于 `Sources/Coda`，移动端资源位于 `ios/Heartbeat/Assets.xcassets`。跨平台产品身份由根目录的 `Config/AppIdentity.xcconfig` 定义。`project.yml` 定义 XcodeGen 工程，生成的工程也纳入版本管理。修改工程定义后运行 `make project`。

CarPlay 单元测试源码位于根目录的 `Tests/HeartbeatCoreTests`，使用 `HeartbeatCoreTests` Scheme。界面测试源码位于 `HeartbeatUITests`，使用 `Heartbeat` Scheme。两个模拟器测试入口分别是 `make ios-test` 和 `make ios-uitest`，可以通过 `IOS_DESTINATION` 指定目标。

正式版标识为 `com.maoyue.app`，主屏显示名 Meowlody（由 `Config/AppIdentity.xcconfig` 的 `CODA_APP_NAME` 经 `INFOPLIST_KEY_CFBundleDisplayName` 注入）。开发安装通过构建参数覆盖为 `com.maoyue.app.dev`，显示 Meowlody Dev，不修改项目默认团队配置。内部 target / scheme / `.app` 文件名仍为 Heartbeat，不影响显示名与标识。

```sh
xcodebuild -workspace ios/Heartbeat.xcworkspace -scheme Heartbeat -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath /tmp/coda-device-build \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$CODA_DEVELOPMENT_TEAM" \
  PRODUCT_BUNDLE_IDENTIFIER=com.maoyue.app.dev \
  INFOPLIST_KEY_CFBundleDisplayName='Meowlody Dev' build
```

命令在仓库根目录执行。签名团队需匹配有效证书和设备描述文件。

CarPlay 默认关闭，仅拥有 Apple 授权后执行 `make configure-carplay`。不要为重命名开启新的权限。
