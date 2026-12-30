---
date: 2026-12-31
title: Windows 深目录下同步暂存及隔离恢复失败
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# Windows 深目录下同步暂存及隔离恢复失败

长临时目录下发布、快照恢复和隔离重建出现 FileNotFoundError。段文件名被重复拼入临时文件名，重建目录下的附件完整路径也可能超过 Windows 默认长度限制。

暂存文件使用同目录独立随机文件名。深层附件目录在解析绝对路径之后使用 Windows 扩展路径，保留子路径和文件校验。test_s3_phase5.py 覆盖暂存路径和超过 260 字符的附件往返。原长路径下的两组 S3 集成测试均已通过。
