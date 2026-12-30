---
date: 2026-12-31
title: 更换存储位置时可能复用旧访问凭据
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 更换存储位置时可能复用旧访问凭据

在保险库尚未绑定时，iOS 手动配置先替换端点再处理空凭据，可能向新端点提交带旧访问密钥 ID 的签名请求。代码审查未发现明文访问密钥或恢复密钥外传证据。

在构造客户端之前比较目标指纹。仅同一位置可沿用完整凭据，变更位置须重新填写两项凭据。导入时沿用相同的目标判断。S3Phase5Tests 覆盖同位置、跨端点、跨桶、半套凭据和完整替换，待 Mac 运行。
