---
date: 2026-12-20
title: 聊天接入记录缓存后，昼夜主题测试缺少查询客户端
module: chat
severity: P3
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 聊天接入记录缓存后，昼夜主题测试缺少查询客户端

## 1. 现象与触发条件

桌面全量测试中，6 项昼夜主题用例在挂载聊天组件时全部报错，未执行到主题断言。

## 2. 根因与架构体检

聊天写入后需要刷新业务缓存，测试单独挂载聊天窗口时缺少应用入口提供的查询客户端。问题局限于测试环境。

## 3. 确定性验证转化评估

[昼夜主题组件测试](../../desktop/tests/components/Landscape.test.tsx) 保留原有时钟、主题切换与卸载检查，6 项均已通过。

## 4. 处理方案与复查条件

每次挂载通过应用的工厂函数创建独立的查询客户端，使用与桌面入口相同的上下文。
