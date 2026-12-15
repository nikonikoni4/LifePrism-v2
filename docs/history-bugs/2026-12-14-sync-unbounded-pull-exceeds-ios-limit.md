---
date: 2026-12-14
title: 同步拉取未分页导致大批量变更超过 iOS 16 MiB 上限时永久卡死在同一游标
module: sync
severity: P0
kind: bug
status: fixed
arch_signal: architecture
verification: hardened
---

# 同步拉取未分页导致大批量变更超过 iOS 16 MiB 上限时永久卡死在同一游标

## 1. 现象与触发条件
- **复现证据（2026-12-14 架构审查，基线 `fefcc93`，后端实测 + iOS 源码静态核对）**：
  - 后端实测：关闭日记镜像以隔离协议开销，在独立临时库保存 17 篇各 1 MiB 的 ASCII 日记正文后从游标 `0` 执行拉取，后端模型一次性序列化出 `17,833,201` 字节响应，且返回 `max_seq=17`、`has_more=false`。
  - iOS 源码核对：`LifePrismSyncCore` 定义的 JSON 响应体上限为 `16,777,216` 字节（16 MiB），传输层 `PinnedTlsSession` 会强制执行该上限并拒绝超限响应。
  - 由于失败发生在应用变更和推进游标之前，后续在相同数据状态下重试拉取将重复触发超限，永久卡死在同一游标（媒体二进制已单独走分片传输，该限制专门影响结构化变更 JSON）。

## 2. 根因与架构体检
- **直接原因**：
  - 后端同步存储一次性提取全部增量行，HTTP 同步宿主固定返回 `has_more=false`。
  - 虽然 Swift 侧对推送已做切批，但 Swift 解码器与 Python 解码器当前均显式拒绝分页响应（不接受 `has_more=true`），单侧修改服务端会破坏现有客户端。
- **架构体检**：
  - 属于 **`architecture`（同步拉取协议缺少分页与上界契约）**。原 MVP 协议假设全量增量 JSON 永远小于单次传输响应上限，在迁入历史数据或大文本日记场景下必然失效。
  - 需要独立的双端协议设计，明确全表统一 `sync_seq` 排序下的字节预算分页、并发写入下的游标语义、跨表游标与断点恢复、分页循环与冲突重试解耦、单条记录超限边界及协议版本兼容性，并沉淀为 ADR。

## 3. 确定性验证转化评估
- **建议验证手段**：`property-state-machine` + `contract-fixture` + `macos-swift-ci`
- **思路 / 缺口说明 / 不可验证理由**：
  - 已建立自动触发的 PR/Push CI（[.github/workflows/ci.yml](../../.github/workflows/ci.yml)），覆盖 `windows-latest` Python 全量检查与 `macos-15` Xcode 16 `swift test` + iOS 无签名构建，原 `macos-swift-ci` 能力缺口已补齐。
  - Windows Python 端已通过失败复现测试（C01 17×1 MiB）与完整回归/属性状态机/精确字节边界验证（Pytest 136/136）；macOS 端已于 2026-12-14 在 GitHub Actions CI（run `49295917781`，提交 `d9a6d21`）完成 `swift test`（9/9 全绿）与 Xcode 16 无签名 iOS 构建及 `Info.plist` 校验。
- **落地位置**：
  - ADR 与共享夹具：[2026-12-14-双端同步分页与断点恢复协议.md](../adr/2026-12-14-双端同步分页与断点恢复协议.md)、[sync_canonical_v2.json](../../contracts/fixtures/sync_canonical_v2.json)、[sync_pagination_v2.json](../../contracts/fixtures/sync_pagination_v2.json)
  - Windows 后端：[test_sync_pagination.py](../../backend/tests/integration/test_sync_pagination.py)、[test_sync_golden_fixtures.py](../../backend/tests/unit/test_sync_golden_fixtures.py)
  - iOS / Swift：[GoldenFixturesTests.swift](../../ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/GoldenFixturesTests.swift)、[SyncEngineTests.swift](../../ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/SyncEngineTests.swift)
  - 自动化 CI：[.github/workflows/ci.yml](../../.github/workflows/ci.yml)

## 4. 处理方案与复查条件
- **当前处理**：已完成双端协议升级与自动化双端 CI 实测全绿（run `49295917781`）：
  - **协议设计与 ADR**：联合 Codex（`gpt-6.3-astra` / `high`）并经用户确认单行 >16 MiB 阻塞边界，定稿 Sync Protocol v2（保持 `/sync/v1/...` 路径，`/sync/v1/changes` GET/POST 强制 `X-LifePrism-Sync-Protocol: 2`，v1/v2 显式 `409 UNSUPPORTED_SYNC_PROTOCOL` 升级提示；8 MiB 软预算 / 16 MiB 硬上界；流式 k-way 归并 + 按传输方向精确 UTF-8 字节计费与复用；固定 `upper_seq` 并发隔离 + 逐页事务提交断点恢复；严格 Push ACK 校验与跨轮宿主序号下界；单行 >16 MiB 先提交前面正常行再以结构化 `413 PAYLOAD_TOO_LARGE` 阻断不跳过）。
  - **Windows Python 后端**：落地 `get_changes_page`、`validate_pull_page_in_context`、`validate_push_ack`、Pull/Push 双向分页循环、流式 16 MiB 响应上限与全套 C01–C34 / 精确边界测试；`backend-windows` CI 全绿（Ruff 0、Pyright strict 0、Pytest 136/136）。
  - **iOS / Swift 侧**：落地流式 `SqliteQueryCursor` k-way 归并、`SyncChangesPage`/`SyncChangesPageWire`、方向感知精确计费、`validatePullPageInContext`/`validatePushAck`、`PinnedTlsSession` 协议头与 413 诊断、`SyncView` 断点提示及 `GoldenFixturesTests`/`SyncEngineTests`；`ios-verify-macos` CI（Xcode 16 `swift test` + `xcodegen` + 无签名 iOS 构建 + `Info.plist` 校验）实跑全绿。
- **复查触发条件**：后续新增可同步业务表或调整分页上界/协议版本时，须同步扩展 `contracts/fixtures/sync_pagination_v2.json` 并通过双端 CI 回归。
