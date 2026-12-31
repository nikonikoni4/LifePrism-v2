---
date: 2027-01-01
title: 绑定变更把预览序号当成冻结点，误拦后台记录并漏检确认错配
module: s3
severity: P1
kind: bug
status: fixed
arch_signal: architecture
verification: hardened
---

# 绑定变更把预览序号当成冻结点，误拦后台记录并漏检确认错配

## 1. 现象与触发条件

检查本机数据后，Windows 持续记录窗口活动。等待确认、Windows Hello 验证和迁移期间，用户即使没有手动修改记录，也可能被要求反复重新检查。在隔离测试中，还能把上一次生成的有效密钥与新的确认编号组合提交。

## 2. 根因与架构体检

原流程假设从展示预览到切换完成期间本机数据静止。持续采样会推进序号，并在同一事务中更新时间、使旧备份证明失效。反过来，外部文件刚被修改、聊天仍在运行时，业务序号可能尚未变化。单独比较序号或整条存储状态都无法正确判定能否切换。确认编号还需要约束操作类型和当次展示的恢复密钥。

## 3. 确定性验证

- `property-state-machine` 已落地于 `backend/tests/integration/test_s3_storage_change.py` 的 `test_rebuild_state_machine`，组合重复检查、错配操作或密钥、过期编号、活动采样、读回网络故障、确认和重放。核对唯一活动绑定、原库保留及记录完整性。
- 同文件的隔离用例和 `backend/tests/integration/test_s3_phase4_snapshots_and_handover.py` 用实际 SQLite 事务覆盖活动、自动分类的创建与撤销、手动修改、窗口删除、活跃聊天、绑定变化、后台补传和解绑。
- `desktop/tests/components/SyncSettings.test.tsx` 验证失效时清空旧计划，重新检查后需要重新确认。

## 4. 处理方案

预览说明用户正在确认的操作。验证完成后，安全副本的实际序号决定上传范围。切换前重新读取文件变更并检查活动会话。仅允许可识别的后台活动和自动分类，在切换事务内为新库登记待上传项。真实编辑、删除和绑定冲突继续阻止切换。恢复密钥只在短期确认中保留摘要，不能串用预览。
