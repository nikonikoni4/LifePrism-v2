---
date: 2027-01-01
title: iOS 同步将附件总大小和分段请求的错误信息误判为响应超限
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# iOS 同步将附件总大小和分段请求的错误信息误判为响应超限

## 1. 现象与触发条件

iPhone 已绑定，点击「立即同步」出现 `S3_RESPONSE_TOO_LARGE`。修复前的 macOS 回环测试使用一个 4 MiB 附件对应的 4,194,368 字节密文，查询文件大小时即触发同一错误。未读取用户存储桶，仅凭旧错误码无法确定用户命中的具体请求。

## 2. 根因与架构体检

按照 [RFC 9110 §8.6](https://www.rfc-editor.org/rfc/rfc9110#section-8.6)，HEAD 和 304 中的 Content-Length 可以描述完整文件大小。iOS 网络代理错误地将这个值与本次可读的正文上限比较。另一个问题出现在分段读取失败时，服务商的错误信息常常比分段末尾剩下的几十字节长，旧逻辑会提前中断并掩盖 404、412 等状态。

两处缺陷都位于 iOS 的 HTTP 响应处理。保留对象格式、身份验证、已绑定设备和断点续传协议。

## 3. 确定性验证

- `ios/Packages/LifePrismCore/Tests/LifePrismCoreTests/S3SigV4AndClientTests.swift` 使用 URLSession 和本机回环服务验证大附件的 HEAD 与分段读取、304 携带文件长度、短分段的 403、404、412。带长度与未声明长度的正文都须执行上限检查，错误信息不得写入附件。
- `ios/Packages/LifePrismCore/Tests/LifePrismCoreTests/S3ObjectSyncEngineTests.swift` 的 `testBoundPhoneResumesEncryptedAttachmentThroughHTTP` 用临时数据库模拟两台已绑定的设备。首次拒绝最后 64 字节，重试时禁止重新读取第一段，验证绑定保留、断点恢复和最终附件完整性。

## 4. 处理方案

HEAD 与 304 不用声明的文件长度预判正文超限。正常下载遵守对象和分段各自的上限，控制及错误响应使用独立的 4 MiB 上限。接收时仍累计实际字节数，超限立即中止。设置页分别说明响应超限、分段读取异常与云端文件更新。
