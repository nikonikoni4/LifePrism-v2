---
date: 2026-12-19
title: 全屏聊天无法唤醒顶部 Dock
module: chat
severity: P2
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# 全屏聊天无法唤醒顶部 Dock

## 1. 现象与触发条件

进入全屏聊天后，将鼠标移至窗口顶部无法显示 Dock，用户需要先退出聊天才能切换模块。

## 2. 根因与架构体检

全屏聊天使底层页面进入 `inert` 状态，页面内的导航触发区也随之失效，并被全屏窗口遮住。问题出在导航组件挂载位置。

## 3. 确定性验证转化评估

[聊天框架组件测试](../../desktop/tests/components/ChatFrame.test.tsx) 验证全屏导航可交互、取消跳转仍停留在聊天、成功跳转后保留草稿以及窄屏侧栏仍阻止背景交互。另用 Playwright 在隔离 Electron 窗口实测顶部悬停、跳转设置和返回聊天。

## 4. 处理方案与复查条件

全屏时将同一套导航渲染在聊天对话框内。底层页面保持挂载并禁用交互，导航确认通过后才收起聊天。
