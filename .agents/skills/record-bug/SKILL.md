---
name: record-bug
description: 快速将项目中出现的 Bug、已知局限（limitation）或技术债（debt）记录到 docs/history-bugs/，并强制完成一次轻量架构体检与确定性验证线索留存。当修完一个 Bug、排查出暂无法解决的问题、明确记下不想修的局限或没空修的技术债、或要求记录到 history-bugs 时触发。
---

# 记录问题与架构体检（record-bug）

本 Skill 定位为**高频、极速、零负担记账**：只负责把问题事实、架构体检信号和验证线索干净地写入 `docs/history-bugs/`，**绝不修改任何业务代码、测试或验证配置**。

## 刚性红线

1. **只写文档，不动代码**：严禁在本 Skill 中修改源码、`pyproject.toml`、Linter 配置或测试文件；真正转化为机器检查交给 `harden-from-bugs` Skill。
2. **绝不脑补事实**：所有现象、根因、处理状态必须基于当前对话或用户明确给出的事实；关键归类不确定时先用 1～2 句向用户确认。
3. **小错照常记录，靠分级降噪**：不必替用户过滤 P3 小错；历史记录只追加、不维护手工 `index.md`，不贴大段易过时的源码和具体行号。

## 执行流程（5 步）

### 第 1 步：提取事实并补齐关键缺口
- 从当前上下文中提炼：所属模块（`module`）、现象与触发条件、直接原因、当前处理方式。
- 若无法确定以下任一项，先简短向用户确认后再落盘：
  - 属于 `bug`（故障）、`limitation`（当前无意愿解决）还是 `debt`（有意愿但当前没空解决）；
  - 当下状态是 `fixed`、`unresolved`、`accepted` 还是 `deferred`。

### 第 2 步：定级与分类
按 [references/bug-record-template.md](references/bug-record-template.md) 确定 frontmatter：
- `severity`：`P0`（数据丢失/同步损坏/主流程崩）、`P1`（核心功能或统计错误）、`P2`（局部边界异常）、`P3`（小错或 AI 重复小毛病）。
- `kind` 与 `status` 严格对应：`bug -> fixed|unresolved`，`limitation -> accepted`，`debt -> deferred`。

### 第 3 步：强制架构体检 + 同模块警报
1. 判断 `arch_signal`：
   - `implementation`：局部编码、边界判漏、逻辑写错；
   - `architecture`：原方案假设失效、模块边界设计不适配新需求、被迫在旧结构上叠补丁；
   - `external`：操作系统、第三方库或外部服务固有约束。
2. **同模块警报检查**：快速扫描 `docs/history-bugs/` 下同一 `module` 的已有记录。若加上本次记录后，该模块累计出现 **≥ 2 条** `arch_signal: architecture`，必须在回复中**显式亮起架构重构警报**（列出相关历史记录标题，提醒用户停下继续打补丁，评估是否发起 ADR 重构）。

### 第 4 步：留存确定性验证线索（只评估，不落地）
- 对照 `.agents/skills/harden-from-bugs/references/verification-catalog.md` 中的已有手段与可扩展方向，用 1 句话判断该问题**能否用确定性验证拦截**：
  - 若有潜力转化为现有验证手段 → 标 `verification: pending`，写清初步候选手段；
  - 若工程上可验证但当前仓库缺少对应工具（如缺浏览器自动化、iOS UI 测试）→ 标 `verification: capability_gap`，写明缺少哪类能力；
  - 若本质不适合确定性验证（如纯主观审美、外部服务偶发故障）→ 标 `verification: unverifiable`，写明理由。

### 第 5 步：写入文档并简洁汇报
- 路径：`docs/history-bugs/YYYY-MM-DD-<module>-<slug>.md`（小写英文/拼音短横线 slug，遵循 `references/bug-record-template.md`，删除模板末尾注释块）。
- 向用户输出简短摘要：文件链接、定级与分类、`arch_signal` 结论（含是否触发同模块警报）、`verification` 状态。
- 若本次为 `P0`/`P1` 且 `verification: pending`，轻提示一句：*“随时可调用 `harden-from-bugs` 将它固化为确定性检查。”*
