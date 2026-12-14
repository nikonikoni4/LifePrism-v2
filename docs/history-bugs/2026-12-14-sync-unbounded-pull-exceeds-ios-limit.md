---
date: 2026-12-14
title: 同步拉取未分页导致大批量变更超过 iOS 16 MiB 上限时永久卡死在同一游标
module: sync
severity: P0
kind: bug
status: unresolved
arch_signal: architecture
verification: pending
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
  - Windows Python 端已通过失败复现测试（C01 17×1 MiB）与完整回归/属性状态机/精确字节边界验证（Pytest 136/136）；Swift 端测试与双端共享黄金夹具已实现并通过 Codex 静态审查，待 push/PR 触发 macOS CI 实跑绿灯后升级为 `hardened`。
- **落地位置**：
  - ADR 与共享夹具：[2026-12-14-双端同步分页与断点恢复协议.md](../adr/2026-12-14-双端同步分页与断点恢复协议.md)、[sync_canonical_v2.json](../../contracts/fixtures/sync_canonical_v2.json)、[sync_pagination_v2.json](../../contracts/fixtures/sync_pagination_v2.json)
  - Windows 后端：[test_sync_pagination.py](../../backend/tests/integration/test_sync_pagination.py)、[test_sync_golden_fixtures.py](../../backend/tests/unit/test_sync_golden_fixtures.py)
  - iOS / Swift：[GoldenFixturesTests.swift](../../ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/GoldenFixturesTests.swift)、[SyncEngineTests.swift](../../ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/SyncEngineTests.swift)
  - 自动化 CI：[.github/workflows/ci.yml](../../.github/workflows/ci.yml)

## 4. 处理方案与复查条件
- **当前处理**：
  - **协议设计与 ADR（已完成，2026-12-14）**：联合 Codex（`gpt-6.3-astra` / `high`）并经用户确认单行 >16 MiB 阻塞边界，定稿 Sync Protocol v2（保持 `/sync/v1/...` 路径，`/sync/v1/changes` GET/POST 强制 `X-LifePrism-Sync-Protocol: 2`，v1/v2 显式 `409 UNSUPPORTED_SYNC_PROTOCOL` 升级提示；8 MiB 软预算 / 16 MiB 硬上界；流式 k-way 归并 + 按传输方向精确 UTF-8 字节计费与复用；固定 `upper_seq` 并发隔离 + 逐页事务提交断点恢复；严格 Push ACK 校验与跨轮宿主序号下界；单行 >16 MiB 先提交前面正常行再以结构化 `413 PAYLOAD_TOO_LARGE` 阻断不跳过）。
  - **Windows Python 后端（已完成并实测通过）**：已落地 `get_changes_page`、`validate_pull_page_in_context`、`validate_push_ack`、Pull/Push 双向分页循环、流式 16 MiB 响应读取上限与全套 C01–C34 / 精确边界测试；Ruff 0、Pyright strict 0、零 suppression、Pytest 136/136 全绿。
  - **iOS / Swift 侧（代码与测试已落地，待 macOS CI 实跑）**：已完成 `LifePrismSyncCore`（流式 `SqliteQueryCursor` k-way 归并、`SyncChangesPage`/`SyncChangesPageWire`、方向感知精确计费、`validatePullPageInContext`/`validatePushAck`、`PinnedTlsSession` 协议头与 413 诊断、`SyncView` 断点提示）及 `GoldenFixturesTests`/`SyncEngineTests`，并通过 Codex 全量静态审阅（4 项 P1 与 3 项 P2 均已双端修复）。因本地为 Windows 环境无法运行 `swiftc`/`xcodebuild`，暂保持 `status: unresolved`、`verification: pending` 等待推送后 macOS CI 验证通过。
- **复查触发条件**：推送/PR 触发 `.github/workflows/ci.yml` 且 `ios-verify-macos`（`swift test` + iOS 无签名编译）绿灯通过后，将本记录升级为 `status: fixed`、`verification: hardened`。
