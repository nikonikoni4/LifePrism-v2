---
date: 2026-12-31
title: 独立备份切换日志模式后仍残留 SQLite 辅助文件
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 独立备份切换日志模式后仍残留 SQLite 辅助文件

Mac 回归发现只读查询成功但辅助文件仍存在。Windows SQLite C API 在持久 WAL 模式下复现了关闭后残留 WAL 和 SHM 的情况。只检查日志模式不足以保证目录中仅有数据库文件。

备份完成后检查截断、日志模式和同步关闭结果，再清理新目标的辅助文件。源库和预先存在的文件不参与清理。S3Phase4SnapshotAndHandoverTests 分别检查备份结束、只读打开及关闭三个阶段，另测目标已存在时拒绝写入。Swift 实机行为待 Mac 回归。
