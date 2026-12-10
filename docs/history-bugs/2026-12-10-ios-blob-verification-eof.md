---
date: 2026-12-10
title: iOS 附件校验误判正常文件结束
module: ios
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# iOS 附件校验误判正常文件结束

## 1. 现象与触发条件

iOS 同步在流式校验本地附件时误判文件损坏。有一次模拟 Wi-Fi 中断的 macOS 测试中，断点续传从 0 字节重新开始，另一台设备也未收到 iOS 本地附件。[失败运行](https://github.com/nikonikoni4/LifePrism-v2/actions/runs/48559948694)

## 2. 根因与架构体检

`FileHandle.read(upToCount:)` 到达文件末尾时可能返回 `nil`。原实现把正常结束和读取异常都转换成验证失败，导致完整读取后也无法比较 SHA-256。问题位于本地附件存储的流式读文件循环。

## 3. 确定性验证

现有 XCTest `testTwoNodeBidirectionalSyncConflictsAndResumableBlobs` 使用临时数据库和模拟传输，验证断网后续传剩余 90 字节，并比较双向传输后的附件内容。该测试在修复前失败，在修复后的 macOS 工作流通过。[验证运行](https://github.com/nikonikoni4/LifePrism-v2/actions/runs/48562144840)

## 4. 处理方案

正常到达文件末尾后计算并比较 SHA-256。读取抛出错误时仍判定校验失败。
