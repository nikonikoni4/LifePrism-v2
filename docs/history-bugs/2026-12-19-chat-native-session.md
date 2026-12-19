---
date: 2026-12-19
title: 聊天未保存原生会话，跨轮丢失工具上下文
module: chat
severity: P1
kind: bug
status: fixed
arch_signal: architecture
verification: hardened
---

# 聊天未保存原生会话，跨轮丢失工具上下文

## 1. 现象与触发条件

聊天调用工具后无法从本机文件追溯各步的执行过程。下一轮请求只保留问答，缺失上一轮的工具调用和返回值。工具执行前的过渡文本可能进入最终回答。

## 2. 根因与架构体检

运行时每轮都从 SQLite 问答重新构建临时 Session，并在轮末关闭上下文。问答适合界面展示，无法还原模型请求、工具配对或重试。该边界使内核已有的事件持久化和重放机制失效。

## 3. 确定性验证转化评估

使用 pytest 在临时库中模拟多步调用、失败、进程中断、重启、文件损坏及特殊换行符。核对事件序列、下一轮请求和最终答复。Vitest 检查按轮读取、继承请求配置及预览范围。

- `backend/tests/integration/test_agent_runtime.py`
- `packages/myagent/tests/agent/core/test_session_binding.py`
- `desktop/tests/main/sessionTrace.test.ts`
- `desktop/tests/components/DeveloperCenter.test.tsx`

## 4. 处理方案与复查条件

按会话复用 myagent 上下文，使用原生 JSONL 恢复可继续发送的消息。失败或中断轮次保留在文件中，从后续请求排除。SQLite 保存问答、执行索引和脱敏统计。旧记录仅导入已有的完整问答。
