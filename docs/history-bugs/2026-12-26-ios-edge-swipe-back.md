---
date: 2026-12-26
title: iOS 自定义导航页侧滑无法返回或越过内部层级
module: ios
severity: P2
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# iOS 自定义导航页侧滑无法返回或越过内部层级

## 1. 现象与触发条件

用户多次反馈多个页面无法侧滑返回。全部记录、外部导入和按类型打开的记录共用一个页面。心情页还包含在记录列表和新建页之间切换的路径，日记编辑可能有未保存正文。

## 2. 根因与架构体检

记录页隐藏系统导航栏和返回按钮时漏接了已有的手势组件。此前手势只控制整页能否弹出，无法执行页内返回或调起已有的草稿确认。心情页从记录列表新建时会禁用侧滑，从评分页进入历史时又允许直接弹出整个模块。属于导航组件接入与状态处理遗漏。

## 3. 确定性验证转化评估

- `static-lint` 已加固。`scripts/check_ios_navigation.py` 接入 `just ios-navigation-check`、增量、全量和 CI。保留原记录页并迁移其他视图时，唯一违规文件为 `RecordsView.swift`，退出码 1。改用共享组件后 67 个 Swift 文件中违规数为 0。
- `ios-ui-test` 的回归用例在 `ios/UITests/NavigationTests.swift`。以测试提交 `e748f25` 的[模拟器运行](https://github.com/nikonikoni4/LifePrism-v2/actions/runs/51883243885)为修复前基线，修复版须通过全部 8 条路径。以当次 `iOS Navigation` 结果判断交互是否通过，静态规则和 IPA 构建不能替代手势验证。

## 4. 处理方案与复查条件

标签根页由 `RootTabView` 统一隐藏导航栏。入栈页面通过 `customBackNavigation` 同时获得自定义页头和左缘返回。普通返回走 UIKit，心情内部返回和草稿确认共用按钮逻辑。保存、转场或显示模态页面时禁止误退。真机复查重点为滑动中止、调分、横滑切日及弹窗取消后的内容。
