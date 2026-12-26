# 项目确定性验证能力目录（Verification Catalog）

> 本文件是 `harden-from-bugs` Skill 的**可扩展验证能力注册表**。
> 随着 LifePrism 演进（如接入浏览器/Electron E2E、iOS 原生测试、跨端契约夹具、性能基线等），直接向本文件追加或更新条目状态，无需修改 Skill 核心流程。

---

## 一、选型总原则

1. **越靠前越便宜**：能用静态规则（毫秒级）挡住的，不用单测；能用强类型编译期证明的，不留到运行时；能用属性测试打真实代码的，不盲目上纯数学证明。
2. **按真实痛点演进**：不要为假想场景提前接入重工具；当 `docs/history-bugs/` 出现 `capability_gap` 积累（同类型 ≥ 2 条或 P0/P1）时，再将下方「扩展预留」手段升级为「已启用」。

---

## 二、已规划 / 可用验证手段清单

### 1. `static-lint` — 静态规则与格式检查
- **iOS 导航已启用**。运行 `just ios-navigation-check`，同时由 `just check-changed`、`just check-all` 和 CI 执行。`scripts/check_ios_navigation.py` 以源码模式检查直接隐藏导航栏或返回按钮的调用。只允许标签根视图和共享返回组件设置，违规文件数须为 0。不得按业务文件名豁免。该规则不能证明滑动时的行为，须与 `ios-ui-test` 配合。
- **适用平台与工具**：Python (`Ruff`) / TypeScript (`Oxlint` or `Biome`) / Swift (`SwiftLint`)
- **擅长拦截**：语法坏味道、静默吞异常、未使用导入、禁用危险 API（如 Electron 禁用 `window.alert/confirm`）、测试里写 `sleep` 等可模式匹配的错误。
- **无法拦截**：跨文件类型流错误、运行时具体数值边界。
- **防放水红线**：禁止无理由 `# noqa` / `disable` 注释；禁止删掉已有规则大类。

### 2. `type-contract` — 严格静态类型与边界强契约
- **状态**：`待项目初始化接入`（核心基础）
- **适用平台与工具**：Python (`Pyright strict` + `Pydantic`) / TypeScript (`tsc --noEmit --strict`) / Swift (编译器强类型)
- **擅长拦截**：空值漏判、字段拼错、上下游数据结构变更不同步（如写侧改多模态、读侧忘改）、同为 `str` 的概念混用（用 `NewType` 隔离如 `ProviderId` vs `DisplayName`、`UtcDateTime` vs `LocalDate`）。
- **前提条件**：外部脏数据在入口一次性归一化，内部模块输入输出禁用 `Any`、裸 `dict` 和模糊联合类型。
- **防放水红线**：严禁降级 `strict` 模式；严禁裸写 `# type: ignore` 或 `@ts-ignore`。

### 3. `arch-schema-test` — 架构依赖与数据库 Schema 适应度测试
- **状态**：`待项目初始化接入`（核心基础）
- **适用平台与工具**：Python (`import-linter` + `pytest` SQLite `PRAGMA` 元测试)
- **擅长拦截**：AI 偷懒跨层调用或间接绕路循环依赖（如 `domain` 依赖 `FastAPI` 或 `sqlite3`）；新建同步表漏掉 `updated_at NOT NULL`、误用 `AUTOINCREMENT` 主键等全库结构违规。
- **防放水红线**：分层白名单/黑名单变更需用户显式批准，不可悄悄加例外绕过。

### 4. `property-state-machine` — 基于属性的测试与状态机测试
- **状态**：`待项目初始化接入`（核心逻辑重点）
- **适用平台与工具**：Python (`pytest` + `Hypothesis` / `RuleBasedStateMachine`)；Swift (`SwiftCheck` 或自定义 fuzzing)
- **擅长拦截**：空列表/极值/无上限豁免等边界崩溃；往返序列化失真；幂等性破坏（重复打卡/重复导入）；多动作乱序组合引发的状态机漏洞（如暂停后改频率、跨挑战升级断火花、日记 File↔DB SSOT 并发丢字）。
- **防放水红线**：`@rule` 动作集必须覆盖所有修改状态的入口；输入策略必须显式包含非法/越界范围；`@invariant` 必须校验真实业务底线（绝不只断言“不抛异常”），不得 Mock 掉被测核心逻辑。

### 5. `formal-model` — 设计期形式化模型检测
- **状态**：`按需使用`（仅限核心复杂协议）
- **适用平台与工具**：`Quint`（`quint run` 模拟 / `quint verify` 符号穷举）
- **擅长拦截**：写代码前的协议/状态机设计逻辑漏洞——尤其专治**无云端双端离线同步**中的断网中断、游标黑洞、空状态反盖、删除复活、并发交错冲突。
- **明确不适用**：普通 CRUD、UI 交互、外部 IO、性能与主观体验。
- **防放水红线**：模型中的动作必须覆盖真实异常场景（如同步中途写入、断网、单端重置），不能只写理想正常流。

---

### E3. `ios-ui-test` — iOS 模拟器交互验证
- **已接入**。在配有 Xcode 16、iOS 18 模拟器和 XcodeGen 的 Mac 上运行 `just ios-navigation-test`。修改 iOS 代码时由 `.github/workflows/ios-navigation.yml` 在独立模拟器运行 `ios/UITests/NavigationTests.swift`。
- **适用范围**。XCUITest 从左屏边缘发起拖动，检查返回目标、内部层级和草稿取消。用例必须全部执行且通过，空套件和跳过均失败。模拟器不能代替真机帧耗时、声效或不同系统版本的手感验证。
- **防放水**。每次启动使用独立临时库，不读取配对配置。禁止通过点击返回按钮、直接改导航栈、仅检查手势声明或模拟业务逻辑替代滑动。必须验证目标界面能操作。

## 三、扩展预留手段（自进化候选池）

> 当相关技术栈落地或 `docs/history-bugs/` 出现对应 `capability_gap` 积累时，按需激活并移入上方「已启用」区。

### E1. `contract-fixture` — 跨语言共享 Golden 契约夹具
- **状态**：`预留（启动 iOS / 双端同步时激活）`
- **适用场景**：Windows（Python）与 iOS（Swift）必须 100% 行为一致的规则（自定义记录写入强校验、空值/`0` 语义、UTC 日期切分、同步包编解码、日记冲突副本判定），由 `contracts/fixtures/*.json` 驱动双端测试共用。

### E2. `browser-e2e` — 浏览器 / Electron 真实界面自动化验证
- **状态**：`预留（出现 UI 交互/布局回归痛点时激活）`
- **适用场景**：纯单测抓不到的前端真实渲染与交互 Bug——如焦点丢失、滚动条竞态跳动、弹窗 z-index 层叠遮挡、真实键盘快捷键与页面跳转流（如 Playwright / Electron 自动化 + 隔离测试库 + 截图对比）。

### E4. `perf-memory-guard` — 性能与资源泄漏基线测试
- **状态**：`预留（按需激活）`
- **适用场景**：防止对话框/监听器内存泄漏、大列表卡顿、图片/视频压缩体积超限或长周期 Report 聚合超时。

---

## 四、如何向本目录注册新验证手段（自进化规范）

引入任何新验证手段时，直接在本文件按统一 5 要素追加或更新状态：
1. **手段 ID 与名称**（简短英文 kebab-case ID，供 Bug 文档第 3 节引用）；
2. **当前状态**（`已启用` / `待接入` / `预留`）与执行命令（最好接入 `justfile`）；
3. **擅长拦截的 Bug 类型**与明确不适用边界；
4. **防放水红线**（防止 AI 走捷径绕过该检查）；
5. 更新后，提示回扫 `docs/history-bugs/` 中对应的 `verification: capability_gap` 旧记录。
