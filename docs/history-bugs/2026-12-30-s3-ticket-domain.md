---
date: 2026-12-30
title: 跨端退服票据签名不一致
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 跨端退服票据签名不一致

## 现象与原因

Mac 运行 Phase 4 测试时复现。Swift 缩短了签名域前缀，导致相同正文的 707 字节票据仅签名不同。属于局部实现偏差。

## 处理和回归

签名域与 Python 对齐为 LP2-RETIRE-TICKET|。固定测试种子，比较完整票据字节并独立验签。回归用例在 S3Phase4SnapshotAndHandoverTests.swift，修正后仍待 Mac 复验。
