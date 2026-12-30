---
date: 2026-12-30
title: 独立 SQLite 备份只读打开失败
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 独立 SQLite 备份只读打开失败

## 现象与原因

Mac 运行 Phase 4 测试时复现。Online Backup 复制了 WAL 模式。离线副本首次 prepare 可能需要不可用的共享内存文件。属于局部实现偏差。

## 处理和回归

备份完成后检查 checkpoint 和 DELETE 模式。离线副本使用编码后的 immutable URI，在线快照保留 WAL 可见性。回归用例在 S3Phase4SnapshotAndHandoverTests.swift，修正后仍待 Mac 复验。
