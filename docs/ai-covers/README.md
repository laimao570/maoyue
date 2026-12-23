# AI 预生成动态封面库（方案，未上传，等批准）

## 托管二选一，推荐 A

- **A（推荐）：放进现有软件源仓库 `laimao570/yixia-source` 新目录 `ai-covers/`**
  - 索引：`ai-covers/index.json`，视频：`ai-covers/videos/<歌手>-<专辑>.mp4`
  - App 拉取：`https://raw.githubusercontent.com/laimao570/yixia-source/main/ai-covers/index.json`
  - 好处：不用新建仓库、不用多维护一处；和赖猫软件源同一套发布习惯。
  - 注意：GitHub 单文件建议 < 50MB、仓库别塞太多大视频；热门专辑几百张、每张 2–5MB 时仓库会到 GB 级，届时再拆独立仓库或转 Release 资产。
- B：独立仓库 `laimao570/maoyue-ai-covers`。隔离干净，但多一个仓库要维护，订阅者无感知差异。

结论：先 A，库大了再拆 B，App 端只改一个索引 URL。

## 索引格式 v1

见 `sample-index.json`（3 个样本条目，`sample: true`，App 不匹配样本）。
字段：`key`（规范化 `歌手|专辑`）、`artist`、`album`、`albumID`（平台专辑 ID，0=只按 key）、
`videoURL`（直链）、`aspect`（`3:4` 优先 / `1:1`）、`durationSeconds`、
`sha256`（视频校验，不符丢弃）、`coverSHA256`（生成所用静态封面校验，防同名不同封面串图）、
`sample`（样本标记）。

## 制作流程（批准后）

1. 选热门专辑封面（3:4 竖版锚点图，首帧与静态封面一致）。
2. AI 图生视频生成 5–8 秒无声循环，提示词只让封面元素动、其余稳定、文字不变。
3. 转 H.264、720×960（3:4）、≤15MB，算 sha256，写索引条目。
4. 上传到 yixia-source 的 `ai-covers/`，App 自动拉索引匹配下载缓存。

## 样本

- 陈粒《果实》强风版已生成：`guoshi-motion-cover-strong.mp4`（720×1280，8 秒），
  sha256 `8d9c1079fb222ac5e46aedcd598d4bea32ea351c3272de58b758e92a14cb3b58`，
  封面 sha256 `15efcf44132816c55a5204f444d97f637bde9a8bd6933332c2692ebe159ce193`。
  正式入库前建议重裁 3:4（720×960）再算校验。
- 另两个样本条目（烟花、猫眼）只有封面、视频待生成，索引里标 `sample: true` 演示格式。
