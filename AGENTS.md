# Agent Speed 专属注意事项

基于 `zoefix/agent-speed` 的个人定制版（私仓 `newshawn/agent-speed`），保留 iStat 风格堆叠 TPS、缩放滑块与字号/字重控制。

## 零 UI 改动与性能/功耗防退化红线

- 隐藏浮球或遮挡状态（`occlusionState`）下必须销毁 `OrbWindowController` / `CAMetalLayer` 并释放显存，避免恢复隐形 Metal 常驻；
- `BoardsController` 不可见时跳过后台订阅与排序重算；
- 菜单栏保持 `4 Hz` 刷新上限、36 步进收敛与 `NSFont`/文本宽度缓存，避免高频 CoreText 排版；
- 会话追踪保持 `ColdFile` 惰性提升与脏/热集合 `O(active)` 增量索引，冷 SQLite 空闲 60 秒后关闭并配合 `compactIdleState()` 与 `malloc_zone_pressure_relief`。

## 构建、验证与 Fork 保护

- 本机无 `Xcode.app`（无法本地运行 `XCTest`）且无 Docker（无法本地构建静态 Linux relay），ARM64 本地构建与签名使用 `--no-relay`（避免夹带旧版违规 Linux relay；带全新合规 relay 的通用包由 GitHub Actions CI 构建）：
  ```bash
  ./macos/scripts/build-app.sh --arch arm64 --no-relay
  ```
- 性能与功耗验收使用 `AgentSpeedProbe` 配合 `vmmap -summary`、`heap -s`、`sample 3` 与 `top -l 3 -s 2 -d -pid <PID> -stats pid,command,cpu,idlew,csw,mem`；Swift 单元测试在 GitHub Actions CI 验收，交付报告如实区分本地实测与 CI 项。
- 严禁盲目 `merge` 上游提交覆盖自定义菜单栏 UI；更新前先查与 `upstream` 差异再做选择性同步。
