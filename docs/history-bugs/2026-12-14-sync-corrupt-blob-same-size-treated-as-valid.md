---
date: 2026-12-14
title: Windows 同步端仅凭文件长度将同长度损坏附件误判为完整文件且阻断补传修复
module: sync
severity: P0
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# Windows 同步端仅凭文件长度将同长度损坏附件误判为完整文件且阻断补传修复

## 1. 现象与触发条件
- **复现证据（2026-12-14 架构审查，基线 `fefcc93`，独立临时库与测试附件实测）**：
  1. 写入内容为 `good` 的测试附件后，将磁盘上对应内容寻址文件篡改为等长的 `bad!`。
  2. 执行缺失附件检测，缺失列表返回为空；查询上传偏移返回 `4`；下载接口直接将损坏内容 `bad!` 传出。
  3. 即使手工暂存了正确内容的分片，调用上传完成接口仍直接返回成功并清掉健康分片，磁盘最终保留损坏的 `bad!`。
  4. 若将磁盘文件截短，缺失列表仍返回为空，查询上传偏移时则报错 `BLOB_SIZE_MISMATCH`。

## 2. 根因与架构体检
- **直接原因**：
  - `LocalBlobStore` 的存在性检查仅检查文件元数据（是否存在/大小），未区分“文件存在”与“内容已通过 SHA-256 摘要校验”。
  - 同步引擎完成上传路径在看到目标路径存在同长度文件时提前返回成功并清理暂存分片，跳过了底层存储本已实现的摘要校验与原子替换逻辑。
- **架构体检**：
  - 属于 **`implementation`（边界语义混淆与校验捷径）**。底层内容寻址存储本身已有摘要校验与原子替换能力，问题出在同步协调层与存储存在性检查混淆了“存在同长文件”与“内容完整”，导致损坏文件无法通过健康对端自愈。

## 3. 确定性验证转化评估
- **建议验证手段**：`property-state-machine`
- **思路 / 缺口说明 / 不可验证理由**：在独立临时目录中构造等长篡改（`good` → `bad!`）、文件截断、两端均损坏及重复完成请求等故障用例，断言系统能识别损坏并允许健康副本补传，且仅在最终目标文件 SHA-256 与声明摘要一致时才返回已修复并清理暂存分片（同时避免每片全量重算整文件摘要）。
- **落地位置**：
  - [test_sync_blob_integrity.py](../../backend/tests/integration/test_sync_blob_integrity.py)（含等长篡改与截断复现用例 + D01–D15 完整验收矩阵：保留原 mtime 的同长篡改、冷/热缓存非零偏移损坏拦截、双向自愈与业务行/`sync_seq`/游标零副作用、两端均损坏单附件故障隔离、finalize 全状态矩阵、损坏 `.part` 前缀单次重传恢复、并发 finalize 与 `PermissionError` 保留健康 `.part`、空文件损坏修复、`O(N)` 哈希字节量上界、`missing_blobs` 分批，以及 Hypothesis 状态机捕获的 D15：`put`/`put_stream` 落盘后清理残留 `.partial/<sha>.part`）

## 4. 处理方案与复查条件
- **当前处理**：已完成修复与全量验证：
  1. 在 [local_blob_store.py](../../backend/src/lifeprism/contexts/media/infra/local_blob_store.py) 中明确拆分轻量元数据检查（`has` / `stat_size`）与强完整性校验（`has_verified` / `read_verified_chunk`），引入受限内存 LRU 固定块（1 MiB）摘要缓存（不信任 `mtime`，单次全量构建后逐块校验避免每片 $O(N^2)$ 重算），并将 `finalize_partial`、`put`、`_commit_ingest_temp`、`write_chunk`、`reset_partial_if_oversized` 统一收口到单 SHA 锁内（健康目标优先，重复 finalize 幂等，发布失败保留健康 `.part`，修复后流式复验，本地 `put`/`put_stream` 提交健康副本时同步清理过期 `.partial/*.part`，只读探测绝不静默删除 `.bin`）；同步在 iOS [LocalBlobStore.swift](../../ios/Packages/LifePrismSyncCore/Sources/LifePrismSyncCore/LocalBlobStore.swift) 的 `putBytes` 补齐同名残留 `.part` 清理。
  2. 收窄 [ports.py](../../backend/src/lifeprism/contexts/sync/domain/ports.py) 中 `SyncBlobPort` 仅暴露强校验接口，并在 [engine.py](../../backend/src/lifeprism/contexts/sync/application/engine.py) 中移除 `finalize_blob_upload` 与 `blob_upload_offset` 的长度捷径；损坏目标对下载侧返回 `None`（沿用 `404 BLOB_NOT_FOUND` 保证单附件隔离并计入 `blobs_skipped_missing`），对上传偏移允许从 `.part` / `0` 补传修复；同时补齐损坏 `.part` 前缀单次从零重试与 `missing_blobs` 10,000 条分批。
  3. 全量后端回归通过（Ruff 0、Pyright strict 0、零 suppression、Pytest 136/136）。
- **复查触发条件**：若后续修改内容寻址存储布局、分块大小或跨端 blob 同步协议时，复查 D01–D15 回归集。
