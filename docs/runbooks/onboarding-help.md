# 功能介绍与页面帮助

Windows 和 iOS 从 `shared/HelpContent/` 读取同一组声明。当前只有空目录，正式启动、设置和页面不会显示占位内容。示例放在 `shared/HelpPreview/`。

## 增删内容

每条内容独立放在目录第一层的 UTF-8 JSON 文件中，重新构建后生效。以下用测试名称说明格式。

```json
{
  "id": "sample.overview",
  "slots": ["intro", "page:sample", "setting:example"],
  "category": "示例分组",
  "title": "示例标题",
  "text": "示例说明",
  "media": { "file": "sample.png", "alt": "图片简述" },
  "order": 10,
  "edition": 1
}
```

- `id` 是稳定的内容标识。页面和设置也用稳定标识，只用小写字母、数字、点、下划线和短横线，首字符为字母或数字。显示名称和布局可独立调整。
- `slots` 至少有一项。首启和设置复看使用 `intro`，页面用 `page:<id>`，配置用 `setting:<id>`。只在配置里展示时，去掉其他两项。同一内容可在多个入口复用。
- `category` 和 `title` 必填。`text` 和 `media` 可以各自省略，至少保留一项可显示的内容。可选 `platforms` 取 `["ios"]` 或 `["windows"]`，省略时两端都显示。
- `order` 为非负整数，默认 0，两端都按顺序值、内容标识升序排列。`edition` 为正整数，默认 1。
- 媒体与 JSON 同目录。文件名只允许英文字母、数字、点、下划线和短横线，首字符为字母或数字。支持小写扩展名 `png`、`jpg`、`jpeg`、`gif`、`mp4`、`m4v`、`mov`，需要替代文字 `alt`。不加载网络地址或任意路径。建议跨端视频用静音 H.264 MP4，GIF 用短循环。iOS 为每条 GIF 最多保留 60 帧、约 1,200 万像素的缩略帧，较长的演示优先使用视频。遵循仓库媒体管理要求，测试素材和截图不提交。
- 无效声明和同平台重复 ID 自动跳过，不影响其他内容。媒体缺失时保留文字，两者都缺失则不注册该条。损坏的文件显示替代文字。系统开启减少动态效果时，Windows 等待用户主动播放，iOS 优先显示 GIF 首帧或视频替代文字。
- 去掉槽位即从对应入口撤下，删除文件即注销整条。删除页面时移除它自己的按钮并清掉对应声明即可。未被页面使用的槽位不会产生独立入口。目录按构建版本加载，无需挂载时订阅或离开时清理。

## 接入页面

在有帮助需求的页面标题区或配置项旁放一个通用按钮。没有对应内容时按钮不渲染。无需同步中央路由表，不依赖控件坐标或文案，未接入帮助的页面不用改动。

```tsx
import { HelpButton } from '@renderer/shared/help/Help';

<>
  <HelpButton slot="page:sample" />
  <HelpButton slot="setting:example" />
</>
```

```swift
HelpButton(slot: .page("sample"), palette: palette)
HelpButton(slot: .setting("example"), palette: palette)
```

Windows 已有搜索或菜单命令时，可从同一模块导入 `useOpenHelp`，在组件内用 `const openHelp = useOpenHelp('page:sample')` 取得打开函数。结果为空时隐藏命令。

SwiftUI 在工具栏中应连同空 `ToolbarItem` 一起隐藏，参考 `SyncAndPairingView`。回顾页共用 `page:report.view`，配对与同步共用 `setting:sync`，Windows 首页还预留了 `page:home.canvas`。

## 启动和复看

首次在首页具备展示条件时，按当前平台有效 `intro` 内容的最大 `edition` 自动显示一次。无内容、异常启动或优先处理其他提示时不消耗版次。Windows 支持目录、左右键、关闭和 Esc，启动过程中离开首页后当次不再自动打断。iOS 支持滑动、前后翻页、目录选项、返回、完成和下拉关闭。

关闭或完成后，该版不再自动出现。改标题、排序、文案或更新应用不会重弹。仅在需要重新介绍的一组重要更新中，把至少一条导览的 `edition` 提高到超过历史最大值。勾选“不再自动提示”后更高版次也不自动弹出。状态按本机配置保存，演示与正式偏好分开，不参与同步。

有导览时可从“设置 → 功能介绍”随时复看，Windows 还可在设置中搜索“帮助”并按回车。在这里取消勾选可恢复未来新版本提示。手动复看本身不更改版次与勾选状态，页面和配置说明也不会更改导览偏好。

## 本地演示和回归

- Windows 在项目根运行 `pnpm --dir desktop exec electron-vite dev --mode help-preview`。普通开发与正式构建只读取正式目录。若用过演示构建，最后运行 `pnpm --dir desktop run build` 恢复普通构建产物。
- iOS 在 `ios/` 下运行 `xcodegen generate`，使用 Debug 模拟器启动参数 `-LifePrismHelpPreview`。仅在专用测试模拟器中配合 `-LifePrismNavigationTest` 运行隔离测试。Release 不包含演示目录，也不接受该演示开关。
- 首条示例会尝试读取本地可选文件 `shared/HelpPreview/placeholder.png`。该图片不入库，不放图片时可直接验证纯文字降级。演示目录的三条注册只用于检验布局与筛选。
- Windows 运行 `pnpm --dir desktop exec vitest run tests/unit/help.test.ts tests/components/Help.test.tsx`。iOS 在临时模拟器运行 `NavigationTests` 方案的 `LifePrismUITests/HelpTests`。再用普通启动检查空目录、设置和未注册页面无多余入口。
