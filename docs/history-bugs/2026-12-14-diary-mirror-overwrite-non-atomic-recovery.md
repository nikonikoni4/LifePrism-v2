---
date: 2026-12-14
title: Markdown 镜像替换外部文件非原子且崩溃回滚无法恢复外部原文
module: diary
severity: P0
kind: bug
status: fixed
arch_signal: architecture
verification: hardened
---

# Markdown 镜像替换外部文件非原子且崩溃回滚无法恢复外部原文

## 1. 现象与触发条件
- **复现证据（2026-12-14 架构审查，基线 `fefcc93`，独立临时库 + 故障注入实测三个窗口）**：
  1. **读取后外部写入窗口**：镜像服务读到外部 Markdown 旧内容后，外部编辑器在文件替换前写入新内容，随后替换动作直接覆盖新外部文本；强制重新核对仍返回 `noop`，冲突副本为 `0`。
  2. **替换文件后、保存状态前异常窗口**：外部与数据库均有编辑且数据库版本胜出，在保存冲突副本并替换外部文件之后、持久化镜像状态之前抛出异常；SQLite 事务将冲突副本一并回滚，再次核对返回 `aligned_same_content`，文件和数据库都只剩数据库版本，外部原文永久丢失。
  3. **写盘被占用窗口**：模拟外部文件被占用导致写镜像抛出 `PermissionError`，`PUT` 返回 `500`，但随后 `GET` 已读到提交后的新正文，磁盘文件仍为旧版，且健康检查接口的镜像错误集合为空（无可见告警或待重试记录）。

## 2. 根因与架构体检
- **直接原因**：
  - `DiaryMirrorService` 在数据库事务开始前读取外部文件，在冲突分支的数据库事务内部依次写入冲突副本、直接替换磁盘文件、记录镜像状态；SQLite 事务回滚无法撤回已发生的磁盘替换，且未在替换前校验文件是否已变化或保留可恢复备份。
  - 本地保存路径在日记数据库事务提交后才调用镜像，且未像同步钩子路径那样捕获并留存镜像失败状态。
- **架构体检**：
  - 属于 **`architecture`（跨存储一致性边界设计不适配）**。原方案试图在单一 SQLite 事务内同步完成“DB 状态变更 + 外部文件系统不可逆覆盖”，且依赖外部文件在读取至覆盖期间静止不变，这一假设在外部编辑器并发编辑、文件锁占用或进程崩溃场景下必然失效。
  - 与同模块 `diary` 的乐观并发基线缺失问题叠加，提示日记写入与镜像边界需独立完成架构设计（如同日串行化 + 简化 Transactional Outbox 持久化任务 + 覆盖前备份与复检 + 启动崩溃恢复 + 非致命失败上报），并形成 ADR 后再实施，避免继续在现有流程上叠补丁。

## 3. 确定性验证转化评估
- **建议验证手段**：`property-state-machine`
- **思路 / 缺口说明 / 不可验证理由**：构建故障注入与状态机测试，在读取后外部修改、替换前异常、替换后异常、提交前/后异常、文件占用 `PermissionError`、进程重启及重复核对等时点注入故障，断言每一份需保留的原文都能从正文、冲突副本或恢复记录中找回，且重复恢复保持幂等、不产生重复副本。
- **落地位置**：
  - [test_diary_mirror_outbox_recovery.py](../../backend/tests/integration/test_diary_mirror_outbox_recovery.py)（含三窗口复现与 B01–B18 故障注入、多线程并发、`BackendRuntime` 启动恢复与后台重试及真实子进程 `os._exit` 崩溃恢复测试）
  - [test_diary_sqlite_and_mirror.py](../../backend/tests/integration/test_diary_sqlite_and_mirror.py)
  - [test_diary_domain_and_app.py](../../backend/tests/unit/test_diary_domain_and_app.py)
  - [ADR 2026-12-14 Markdown 镜像事务性意图与崩溃恢复](../adr/2026-12-14-Markdown镜像事务性意图与崩溃恢复.md)

## 4. 处理方案与复查条件
- **当前处理**：已完成架构设计与落盘（ADR + 迁移 `0005_diary_mirror_outbox.sql` + `DiaryMirrorService` 6 阶段 Transactional Outbox 状态机 + `LocalDiaryFileStore` M2+ 捕获备份与禁覆盖发布 + 同日锁串行化 + `DiarySyncAdapter` 事务内入队 + 非致命 HTTP `200` / `/api/v1/health` 持久化状态上报 + `BackendRuntime` 启动 `recover_pending()` 与后台 `retry_due()` 循环）。全量后端回归（Ruff 0、Pyright strict 0、Pytest 110/110，含 5 个真实子进程 `os._exit` 崩溃恢复测试）全部通过。
- **复查触发条件**：若后续新增会读写外部文件的本地镜像模块，或更改 `diary_mirror_outbox` / `mirror_recovery/` 契约时复查本记录与对应 ADR。
