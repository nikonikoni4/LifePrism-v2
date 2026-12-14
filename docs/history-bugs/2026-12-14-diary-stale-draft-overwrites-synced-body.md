---
date: 2026-12-14
title: 日记本地保存与删除缺少乐观并发基线校验导致旧草稿静默覆盖新同步正文
module: diary
severity: P0
kind: bug
status: unresolved
arch_signal: architecture
verification: pending
---

# 日记本地保存与删除缺少乐观并发基线校验导致旧草稿静默覆盖新同步正文

## 1. 现象与触发条件
- **复现证据（2026-12-14 架构审查，基线 `fefcc93`，进程内独立临时库 + FastAPI TestClient 实测）**：
  1. 桌面端读取当天日记 `v1`。
  2. 第二节点将该日日记修改为 `v2` 并同步回桌面端，此时桌面 `GET` 已返回 `v2`。
  3. 桌面端将基于 `v1` 打开的旧草稿正常 `PUT` 提交，接口直接返回 `200`。
  4. 再次同步后，两端均只保留旧草稿，且冲突副本数均为 `0`，`v2` 正文静默丢失。
  5. 若尝试在请求体携带 `expected_sync_seq`，请求会因 Schema 未定义该字段而返回 `422`。
- **iOS 侧静态核对**：`LifePrismSyncCore` 的保存路径已支持基线参数，但删除路径仍仅按日期操作，且确认覆盖时传入空基线，在二次确认窗口期内若发生第三次写入同样可能静默覆盖。

## 2. 根因与架构体检
- **直接原因**：
  - 后端保存请求 Schema 只接受正文，不携带客户端打开时观察到的本地基线版本。
  - `DiaryService` 在保存事务中直接读取数据库最新行，再调用领域实体的 `edit` 继承最新行的版本向量（DVV），导致同步合并算法误判用户已阅读 `v2` 并主动覆盖它，无法生成冲突副本。
- **架构体检**：
  - 属于 **`architecture`（方案假设失效）**。原设计假设本地写入口总是直接修改当前最新行，未将“客户端观察到的基线版本 → 后台同步推进 → 本地保存/删除/软删除后重建/二次确认覆盖/幂等重试”纳入统一的乐观并发控制（OCC）契约。
  - 若仅在日记单个接口打局部补丁，后续业务模块（心情、习惯、自定义记录等）将重复出现同类覆盖风险，需要沉淀为可复用的跨模块 OCC 规范并同步对齐 iOS 写入口。

## 3. 确定性验证转化评估
- **建议验证手段**：`type-contract` + `property-state-machine` + `contract-fixture`
- **思路 / 缺口说明 / 不可验证理由**：在 HTTP/服务层契约中以强类型显式建模本地基线与状态（未存在、活跃版本、已软删除），通过状态机/集成测试覆盖旧草稿保存、旧列表删除、软删除后重建、二次确认期间并发同步及相同内容幂等重试，断言拒绝写入返回 `409` 且不消耗 `sync_seq`、不丢失任一正文；iOS 端对齐后需纳入 macOS `swift test` 回归。
- **落地位置**：
  - 后端已落地并实测通过：[2026-12-14-本地业务写入乐观并发控制.md](../adr/2026-12-14-本地业务写入乐观并发控制.md)、[occ.py](../../backend/src/lifeprism/shared/occ.py)、[test_shared.py](../../backend/tests/unit/test_shared.py)、[test_diary_domain_and_app.py](../../backend/tests/unit/test_diary_domain_and_app.py)、[test_http_and_sync_adapters.py](../../backend/tests/integration/test_http_and_sync_adapters.py)
  - iOS 对齐代码与测试已落地（待 macOS CI 实跑）：[OccTypes.swift](../../ios/Packages/LifePrismSyncCore/Sources/LifePrismSyncCore/OccTypes.swift)、[SyncStore.swift](../../ios/Packages/LifePrismSyncCore/Sources/LifePrismSyncCore/SyncStore.swift)、[LifePrismApp.swift](../../ios/App/Sources/LifePrismApp.swift)、[DiaryListView.swift](../../ios/App/Sources/Views/DiaryListView.swift)、[SyncEngineTests.swift](../../ios/Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/SyncEngineTests.swift)、[.github/workflows/ci.yml](../../.github/workflows/ci.yml)

## 4. 处理方案与复查条件
- **当前处理**：
  - **Windows 后端（已完成并回归通过，2026-12-14）**：已落盘 ADR（[2026-12-14-本地业务写入乐观并发控制.md](../adr/2026-12-14-本地业务写入乐观并发控制.md)），采用「Service 与 HTTP 双层强制三态基线 + 必填 `expected_instance_id` + 严格版本优先 + 同事务 `409` 快照 + 零副作用拒绝与幂等」；新增 `lifeprism.shared.occ` 跨模块原语，改造 `DiaryService`、`routes_diary`、`schemas`、`errors` 并通过 Ruff 0 / Pyright strict 0 / Pytest 136/136 全绿验证。
  - **iOS 侧（代码与测试已落地，待 macOS CI 实跑）**：已完成与 ADR A 1:1 对齐——新增 `OccTypes.swift`（`ResourceState`、`ExpectedVersion`、`VersionSnapshot`、`StaleVersionContext`、`verifyExpectedDiaryVersion`），将 `SqliteSyncStore.saveDiary` / `deleteDiary` 改为必传非可选 `expected: ExpectedVersion` 并新增 `getDiarySnapshot`；移除 `LifePrismApp` 二次查询 TOCTOU；改造 `DiaryListView` / `DiaryDetailView`（列表滑动删除带基线与冲突确认、新建改日期与会话/草稿修订号隔离、确认覆盖严格绑定 `ctx.resourceId` 与 `ctx.actualExpectedVersion()` 并防二次并发同步覆盖、同步删除不静默推进基线）并补齐 `testLocalDiaryOccFullLifecycleAndConflictSnapshots`。已通过 Codex 静态审阅并修复全部 3 项编辑器竞态/绑定 P1；因本地为 Windows 环境无法运行 `swift test`，暂保持 `status: unresolved`、`verification: pending` 等待推送后 `.github/workflows/ci.yml` 的 `ios-verify-macos` 绿灯。
- **复查触发条件**：推送/PR 触发 `.github/workflows/ci.yml` 且 `ios-verify-macos`（`swift test` + iOS 无签名编译）绿灯通过后，将本记录更新为 `status: fixed`、`verification: hardened`；后续新增业务写入口时核查是否复用 `lifeprism.shared.occ` / `OccTypes.swift`。
