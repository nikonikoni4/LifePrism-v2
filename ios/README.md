# LifePrism iOS 客户端

原生 iOS 客户端（`SwiftUI` + 本地 `SQLite`），与 Windows 后端 (`backend/src/lifeprism/`) 保持 1:1 模块化单体与六边形分层，完整覆盖已冻结的 16 张跨端同步表契约（`contracts/sync-schema.v2.json`）。

## 架构与 Target 依赖边界

核心代码位于 [Packages/LifePrismCore/Package.swift](Packages/LifePrismCore/Package.swift)，通过 SwiftPM 多 Target 编译期依赖检查强制隔离边界：

```mermaid
flowchart TD
    App["App (SwiftUI Shell & ViewModels)"] --> Bootstrap["LifePrismBootstrap (AppContainer 组合根)"]
    Bootstrap --> SyncCtx["SyncContext (OCP SyncEngine / SqliteSyncStore)"]
    Bootstrap --> Ctxs["8 个互不依赖的业务 Contexts"]
    Bootstrap --> Adapters["LifePrismAdapters (TLS / Bonjour / Keychain / BYOK LLM / Audio / Image)"]
    Bootstrap --> Infra["LifePrismInfra (SqliteDatabase / Migrations v1-v9 / BlobStore / Paths)"]

    SyncCtx --> Shared["LifePrismShared (Sync v1 JCS / DVV-LWW / OCC / Protocols)"]
    SyncCtx --> Infra
    Ctxs --> Shared
    Ctxs --> Infra
    Adapters --> Shared
    Adapters --> Infra
    Adapters --> SyncCtx
    Infra --> Shared
```

### 8 个业务上下文与 16 张同步表

| Context Target | 同步表 | 说明 |
| --- | --- | --- |
| `DiaryContext` | `diary`, `diary_conflict_copies` | DVV 合并 + 乐观锁基线保护 + 冲突副本 |
| `MediaContext` | `media_attachments` | `media/` 分区内容寻址 Blob |
| `MoodContext` | `mood_entries`, `mood_words`, `mood_factors` | 对齐 `presets_v1.json` 预设种子 |
| `ValuesContext` | `core_values`, `value_scenarios`, `value_filaments`, `commitments` | 删除价值时逐子项 HLC 级联软删 |
| `RecordsContext` | `custom_record_types`, `custom_records` | 支持新建手动类型（含初始字段）；已有结构只读 + 离线已删类型回退浏览/删除 |
| `ActivityContext` | `window_activity`, `activity_categories`, `activity_labels` | 严格只读（Windows 唯一写入权威） |
| `ChatContext` | `chat_session_files` | `session/snapshots/` 分区 + `myagent` JSONL v1 双向同步 |
| `ReportContext` | 无独立表（只读聚合） | 跨表日/周期聚合查询 |

## 验证命令（macOS / CI）

```bash
cd ios/Packages/LifePrismCore && swift test --verbose
cd ios && xcodegen generate
cd ios && xcodebuild -project LifePrism.xcodeproj -scheme LifePrism -sdk iphoneos -destination "generic/platform=iOS" -configuration Release CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```
