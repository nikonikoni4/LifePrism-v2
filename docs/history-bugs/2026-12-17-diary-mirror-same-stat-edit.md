---
date: 2026-12-17
title: 同大小且修改时间不变的外部日记编辑被误报为已同步
module: diary
severity: P1
kind: bug
status: unresolved
arch_signal: implementation
verification: hardened
---

# 同大小且修改时间不变的外部日记编辑被误报为已同步

## 1. 现象与触发条件

日记镜像状态机测试发现，普通核对后 Markdown 文件为 `ext-2`，而数据库仍为 `ext-1`。在隔离临时目录中用两次本地编辑就能复现，无需远端同步。

1. 在空目录写入 `ext-1` 和第二行 `line2`，使用 LF 换行。普通核对并确认数据库与文件一致。
2. 把首行改成 `ext-2`，保持文件大小和纳秒级修改时间与上次核对完全相同。
3. 连续两次普通核对均返回 `noop` 和 `synced`，但正文不同。对此样例强制核对返回 `file_to_db`，正文重新一致，之后普通核对返回 `noop`。

本次复现中外部原文仍在磁盘，未观察到永久丢失。

## 2. 根因与架构体检

[日记镜像服务](../../backend/src/lifeprism/contexts/diary/application/mirror_service.py) 在没有待处理任务且未要求强制核对时，使用文件时间、大小和数据库侧的镜像基线判断能否跳过读取。等长改写并保留时间戳时，这些检查全部通过，服务没有核实磁盘正文就报告已同步。问题定位于跳过核对的条件。

## 3. 确定性验证转化评估

2026-12-18 已用 `property-state-machine` 加固。[镜像测试](../../backend/tests/integration/test_diary_sqlite_and_mirror.py) 中的 `test_normal_scan_imports_same_stat_edit_once` 用真实临时文件和 SQLite 固定复现了等长改写且保留修改时间的情形。修复前首次普通核对错误返回 `noop`。移除仅凭文件属性跳过扫描的分支后，首次核对正确返回 `file_to_db`，正文更新且同步序号只增加一次，第二次核对返回 `noop`。

[日记单元测试](../../backend/tests/unit/test_diary_domain_and_app.py) 中的 `test_diary_service_pure_in_memory_crud_and_mirror_orchestration` 验证正文不变时普通和强制核对都只读一次，日记实体保持不变。日记单元测试、镜像集成测试（含 Hypothesis 状态机）和[恢复测试](../../backend/tests/integration/test_diary_mirror_outbox_recovery.py) 共 37 项通过。

## 4. 处理方案与复查条件

本轮只实现聊天前端，未修改后端。强制核对在本次样例中可恢复一致。下次调整日记镜像扫描或让其他功能依赖镜像最新内容前，应复查普通核对跳过读取的条件。
