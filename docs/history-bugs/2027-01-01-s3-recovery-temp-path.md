---
date: 2027-01-01
title: Windows 深目录下本机恢复密钥的临时文件过长
module: s3
severity: P2
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# Windows 深目录下本机恢复密钥的临时文件过长

## 1. 现象与触发条件

重建状态机测试使用较深的临时目录时，身份验证通过后保存本机恢复密钥失败，返回 `S3_RECOVERY_SAVE_FAILED`。该错误与云端校验错误分开。

## 2. 根因与架构体检

最终文件名包含库标识和库头摘要，保存时继续拼接随机后缀，导致临时路径超过 Windows 默认长度限制。最终文件本身仍可访问，问题位于临时路径构造。

## 3. 确定性验证

`backend/tests/integration/test_s3_hello.py` 的 `test_recovery_atomic_save_near_windows_path_limit` 在接近长度限制的隔离目录验证写入、读回和临时文件清理。Windows 使用实际 DPAPI，系统身份提示由测试替身接管。

## 4. 处理方案

在相同目录中使用独立的短随机临时文件名。保留密钥加密、写后读回核对及原子替换，已保存的密钥路径不变。
