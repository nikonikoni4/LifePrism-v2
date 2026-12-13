---
date: YYYY-MM-DD
title: <简短问题标题>
module: <所属模块，如 sync / habit / diary / custom-records / desktop / ios>
severity: P0 | P1 | P2 | P3
kind: bug | limitation | debt
status: fixed | unresolved | accepted | deferred
arch_signal: implementation | architecture | external
verification: pending | hardened | capability_gap | unverifiable
---

# <简短问题标题>

## 1. 现象与触发条件
- 发生了什么，在什么输入、操作序列或运行状态下触发（不贴大段日志与易过时的代码行号）。

## 2. 根因与架构体检
- **直接原因**：为什么会发生。
- **架构体检**：
  - 这是局部实现失误，还是**现有架构/方案设计本身已不适配当前需求**？
  - 若属架构/方案问题：哪条原设计假设已失效？同类问题在该模块是否已多次出现（警惕 AI 在错误架构上持续打补丁）？

## 3. 确定性验证转化评估
- **建议验证手段**：<对照 `.agents/skills/harden-from-bugs/references/verification-catalog.md` 填写，如 `static-lint` / `type-contract` / `arch-schema-test` / `property-state-machine` / `formal-model` / `缺口:browser-e2e` / `不适用`>
- **思路 / 缺口说明 / 不可验证理由**：（记录阶段 1 句话留线索即可；转化落地后补全说明）
- **落地位置**：`待转化`（转化后填具体规则配置、测试或模型文件路径）

## 4. 处理方案与复查条件
- **当前处理**：已修复的核心原理 / 临时绕过方式 / 当前不处理的原因。
- **复查触发条件**（针对 `unresolved` / `accepted` / `deferred`）：什么情况下需要回来彻底根治？

<!--
字段速查（落盘正式文档时可删去本注释块）：
- severity:
  - P0: 数据丢失、同步损坏、主流程崩溃
  - P1: 核心功能错误、统计失真、配置或安全失效
  - P2: 局部边界异常，存在明确绕过方式
  - P3: 小错、体验瑕疵、AI 重复犯的小毛病
- kind × status:
  - bug（已发生故障）: fixed（已解决）| unresolved（未解决/根因未明）
  - limitation（已知局限）: accepted（知道存在，当前无解决意愿）
  - debt（技术债）: deferred（有意愿解决，当前无空闲）
- arch_signal:
  - implementation（局部实现失误）| architecture（架构或方案不适配）| external（外部平台/依赖限制）
- verification:
  - pending（待评估转化）| hardened（已落地确定性检查）| capability_gap（工程上可验但当前缺工具链）| unverifiable（本质不适合确定性验证）
-->
