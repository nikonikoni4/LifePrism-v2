---
date: 2026-12-31
title: 退服票据签名域对齐后仍未通过逐字节比较
module: s3
severity: P1
kind: bug
status: unresolved
arch_signal: implementation
verification: hardened
---

# 退服票据签名域对齐后仍未通过逐字节比较

Mac 报告两份 707 字节票据不相等。原断言仅展示长度，未保留失败字节，无法据此确认差异来自签名。Swift 源码的字段与夹具一致，Python 签发器和独立的 libsodium 签名均复现原夹具。

退服票据单独使用确定性 Ed25519 签发，保留 CryptoKit 验签。Swift 与 Python 的 Phase 4 测试锁定签名输入摘要、字段和完整字节，测试不再覆盖夹具。待 Mac 解析依赖并运行 testPhase4SwiftMobileRetirementWire 后复查。
