# iOS (`ios/`)

Native iOS client (`SwiftUI` + local `SQLite`). Open this directory directly in Xcode on macOS.

## iOS 界面开发流程（每个模块单独确认）

新增或改版 iOS 界面、交互时，先阅读 [docs/product/ui/iOS界面设计规范.md](../docs/product/ui/iOS界面设计规范.md) 并交付可操作的 HTML 原型，等用户确认该模块的界面和交互后，再写对应的 SwiftUI。根目录要求的计划确认与原型确认分开进行。

1. **先看规范与两端实现。** 阅读 [docs/product/ui/iOS界面设计规范.md](../docs/product/ui/iOS界面设计规范.md)，并查找 `desktop/renderer/features/`、相关 `spaces/` 和 `ios/App/Sources/` 中的现有页面及组件。列出要继承的桌面交互、手机端需要调整的布局，以及用户要求保留的 iOS 能力和入口位置。
2. **先做可交互 HTML。** 严格遵守 [docs/product/ui/iOS界面设计规范.md](../docs/product/ui/iOS界面设计规范.md)（信息 4 桶分层、主次分明与单屏单主行动、异常置顶、零说明书废话、隔离研发与底层诊断参数）。将临时原型放在仓库根目录 `.scratch/` 下，用虚构数据，给每个模块提供可直接打开的入口；迭代修改已有原型时须按版本号或子目录**保留历史版本**，禁止直接覆盖旧版。让用户能在手机宽度下走完主要路径，包括返回、修改和保存。按场景覆盖空态、异常和关键手势，不用静态截图代替交互。
3. **随原型说明实现差异。** 逐项写清「原型做了什么、哪些地方简化或模拟了、正式开发参考哪个 Desktop 文件及组件、iOS 复用什么或如何适配」。写到具体路径和符号，说明应对齐的行为。没有桌面对照的原生交互单独注明。
4. **验证并交给用户试用。** 用窄屏和常用手机尺寸实际操作，检查遮挡、滚动和触控。提供原型链接、试用路径、简化项和未验证项。按反馈迭代新版本（保留历史版本供对比）并重新确认。计划获批、其他模块通过或用户未回复，都不能代替本模块的原型确认。
5. **按确认版本实现并回验。** 只修改已确认的模块，原型中用于演示跳转的浏览页、全局导航等不随之改版。保留现有数据保护逻辑。按相同路径核对原生实现，影响已确认交互的变更先回到原型。

## iOS 交付与真机验收

1. 除非用户另有指定，直接在本地 `main` 分支修改并运行相关检查。核对远端进度，只提交本次变更，推送到项目 GitHub 仓库的 `origin/main`，不强制推送。
2. 在刚推送的分支触发 `.github/workflows/ios-build.yml`（默认 Release），确认运行的 `headSha` 与提交一致。等待 Swift 测试和 Xcode 构建完成。失败时排查并修复本次改动导致的问题，推送后重新打包。
3. 从该次成功运行下载 `LifePrism-unsigned-ipa`，把未签名 IPA 放到仓库根目录 `.scratch/ipa/`。保留已有包，可用提交短哈希区分版本。检查 IPA 包结构、可执行文件与应用标识。不要把 IPA、临时文件或真实数据提交到 Git。
4. 向用户提供 IPA 的本地链接、提交、构建链接、检查结果和本次真机试用要点。**用户自行签名安装并在 iOS 设备上确认。** Agent 不代装，不将构建成功写成真机验收通过。

## Architecture & Module Boundaries

`ios/Packages/LifePrismCore/` mirrors the Windows Modular Monolith + Hexagonal Architecture (`backend/src/lifeprism/`) with **SwiftPM multi-target compile-time dependency boundaries** (14 library targets + 1 test target):

- `LifePrismShared`: Pure primitives (`Types`, UTC/HLC, UUIDv7, `VersionVector`, RFC 8785 `CanonicalJSON`, `SyncRow`, `mergeLwwRow`, table-agnostic OCC types, shared protocols, `SyncCoreError`). Zero dependencies on `SQLite3`, `Network`, `Security`, `SwiftUI`, `UIKit`.
- `LifePrismInfra`: Explicit-SQL `SqliteDatabase` (WAL + nested SAVEPOINTs), migrations v1–v11 (17 synced tables with zero SQLite `FOREIGN KEY`s + local-only chat/preference/cursor tables), `SqliteSyncTableAdapterProtocol` / `SqliteBlobReferenceProviderProtocol` / `SqliteSyncPostHookProtocol`, `LocalBlobStore`, `LifePrismDataPaths` (`isExcludedFromBackup = true`).
- `SyncContext`: OCP `SqliteSyncStore` + `SyncEngine` (k-way bounded pagination, atomic batch apply, post-commit hooks, dual-partition blob sync). Depends ONLY on `LifePrismShared` and `LifePrismInfra` — **never imports any business context**.
- **9 Mutually Isolated Business Contexts** (each depends ONLY on `LifePrismShared` + `LifePrismInfra`):
  - `DiaryContext` (`diary`, `diary_conflict_copies`)
  - `MediaContext` (`media_attachments`)
  - `MoodContext` (`mood_entries`, `mood_words`, `mood_factors`)
  - `ValuesContext` (`core_values`, `value_scenarios`, `value_filaments`, `commitments`)
  - `RecordsContext` (`custom_record_types`, `custom_records`, mobile create-only new manual types + existing schema read-only + deleted-type fallback)
  - `ActivityContext` (`window_activity`, `activity_categories`, `activity_labels`, strictly read-only from Windows)
  - `TimeBlocksContext` (`time_blocks`, standalone bidirectional manual time blocks decoupled from PC activity)
  - `ChatContext` (`chat_session_files`, bidirectional `myagent` JSONL v1 journal, `SessionFilesManager`, `ChatService`)
  - `ReportContext` (pure read-only cross-table aggregation)
- `LifePrismAdapters`: TLS leaf DER SHA-256 pinning (`PinnedTlsSession`), `NWBrowser` Bonjour discovery, Keychain stores (pairing + BYOK LLM API keys), `ProviderImporter` (explicit one-time imports), `ByokLlmClient` (OpenAI + Anthropic SSE), `OnDeviceSpeechInput` (local dictation), `AudioVoiceRecorder` (media recording + RMS metering), `ImageUtilities`.
- `LifePrismBootstrap`: Single composition root (`AppContainer`, `RoutedSyncBlobStore`, `HomeLayoutStore`).

## Local Boundaries

- Offline-first: all core daily flows work with Windows powered off.
- Do NOT expose editing or deleting existing custom record types/field schemas on iOS (iOS may create brand-new manual types with initial active fields via UUIDv7; existing type/field modifications remain Windows-only, and soft-deleted types fall back to read-only view/delete).
- Do NOT seed default `activity_categories` or `quick-note` custom record types on iOS; `window_activity` / `activity_categories` / `activity_labels` are strictly read-only on iOS.
- Persist BYOK secrets only in the device-local Keychain. Pairing and ordinary sync never transfer keys. Only an explicit one-time import of selected online LLM providers from the paired Windows host may carry credentials over pinned HTTPS, after separate sender authorization and recipient confirmation. Keep local services, device defaults and unselected credentials out of transfers. Never put secrets in SQLite, QR payloads, logs, chat history or diagnostics.
- Keep `App/` thin: call `AppContainer` services only; never access `SQLite3`, `Keychain`, or `URLSession` directly in SwiftUI Views.

## Layout

- `Packages/LifePrismCore/`: Multi-target Swift package implementing all 17 synced tables, 9 contexts, adapters, bootstrap, and cross-platform contract XCTests.
- `App/`: SwiftUI iOS 16+ client wired to `AppContainer`.
- `project.yml`: XcodeGen specification (generates `LifePrism.xcodeproj` on macOS).

## Commands

Run on macOS (or via `.github/workflows/ci.yml` / `.github/workflows/ios-build.yml`):

```bash
cd ios/Packages/LifePrismCore && swift test --verbose
cd ios && xcodegen generate
cd ios && xcodebuild -project LifePrism.xcodeproj -scheme LifePrism -sdk iphoneos -destination "generic/platform=iOS" -configuration Release CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```
