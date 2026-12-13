# LifePrism iOS 客户端说明（当前仅为局域网同步测试 MVP）

> [!WARNING]
> **当前 `ios/` 目录下的代码仅为「局域网双向同步真机验证 MVP」**，用于端到端验证 Windows ↔ iPhone 之间的跨端同步协议（Sync v1 规范化、DVV/LWW 合并、TLS 叶证书固定、Bonjour 发现、分片断点续传与云端无签名 `.ipa` 打包链路）。
>
> **它不是正式 iOS 客户端的目标架构。** 在正式开始开发完整 iOS 客户端功能（习惯、情绪、自定义记录、ACT 价值承诺、HealthKit、语音转写等）之前，必须先按成熟的 Windows 后端架构（`backend/src/lifeprism/`）重构为多模块分层结构，**不要**直接在当前扁平化的 `LifePrismSyncCore` 与 `AppViewModel` 中继续堆叠业务功能。

---

## 一、当前 MVP 与成熟 Windows 后端架构的差距

Windows 后端已经沉淀出清晰的 **Modular Monolith + Hexagonal Architecture（模块化单体 + 六边形架构）**；而当前 iOS 同步测试 MVP 为了以最小成本跑通首轮真机联调，做了以下临时简化：

| 维度 | 成熟 Windows 后端 (`backend/src/lifeprism/`) | 当前 iOS 同步测试 MVP (`ios/`) | 为什么正式版不能延续 MVP 写法 |
| --- | --- | --- | --- |
| **模块与分层** | `shared/`、`infra/`、`contexts/{diary,media,sync}`（各自拆分 `domain / application / infra`）、`adapters/`、`bootstrap.py` | 单一扁平包 `LifePrismSyncCore` + 单一大对象 `AppViewModel` | 业务增多后会迅速退化成大泥球，无法用编译器约束单向依赖 |
| **同步扩展性（OCP）** | `contexts/sync/` 完全不认识具体业务表；各业务上下文提供独立 `SyncTableAdapter` 并在 `bootstrap.py` 注册 | `SqliteSyncStore` 硬编码了 `diary`、`diary_conflict_copies`、`media_attachments` 三张表的 SQL 与合并分支 | 每加一个业务模块（如 `mood`、`habits`、`custom_records`）都要改同步核心 |
| **依赖组装与状态管理** | `bootstrap.py`（`AppContainer`）是唯一组合根，业务 `Service` 独立于传输/UI 框架 | `AppViewModel` 同时承担依赖组装、SQLite 调度、Keychain、Bonjour 校验、同步编排与 SwiftUI 状态 | 视图层与基础设施高度耦合，无法对应用层用例做纯内存/快速单测 |
| **架构守卫** | `tests/architecture/test_boundaries.py` 强制校验导入层级、Schema 契约与无导入副作用 | 尚无 SwiftPM Target 级依赖边界隔离 | 容易出现 SwiftUI / `SQLite3` / `Network` 反向污染纯领域逻辑 |

---

## 二、正式 iOS 端目标架构（仿照 Windows 后端 1:1 映射）

正式 iOS 端应直接复刻 Windows 后端的分层模型，并充分利用 **Swift Package Manager 多 Target 编译期依赖检查**，把架构边界变成确定性编译约束（比文档约定更可靠）：

```mermaid
flowchart TD
    App["App (SwiftUI Views / ViewModels)"] --> Bootstrap["LifePrismBootstrap (AppContainer 组合根)"]
    Bootstrap --> DiaryCtx["DiaryContext (domain / app / infra)"]
    Bootstrap --> MediaCtx["MediaContext (domain / app / infra)"]
    Bootstrap --> SyncCtx["SyncContext (domain / app / infra)"]
    Bootstrap --> Adapters["LifePrismAdapters (TLS SyncClient / Bonjour / Keychain / Native)"]
    Bootstrap --> Infra["LifePrismInfra (SqliteDatabase / Migrations / StorageConfig)"]

    DiaryCtx --> Shared["LifePrismShared (纯值对象 / Sync v1 / LWW / VersionVector / Errors)"]
    DiaryCtx --> Infra
    MediaCtx --> Shared
    MediaCtx --> Infra
    SyncCtx --> Shared
    SyncCtx --> Infra
    Adapters --> Shared
    Adapters --> SyncCtx
    Infra --> Shared
```

### 目录与模块映射（Windows ↔ 正式 iOS）

| Windows 后端模块 | 正式 iOS 对应 Target / 模块 | 职责与硬边界 |
| --- | --- | --- |
| `shared/` | `LifePrismShared` | 纯领域原语：`Types`、UTC/HLC、UUIDv7、`VersionVector`、`CanonicalJSON`（Sync v1）、`SyncRow`、`mergeLwwRow`、`SyncTableAdapterProtocol`、`SyncCoreError`。**禁止依赖 `SQLite3`、`Network`、`Security`、`SwiftUI`、`UIKit`。** |
| `infra/db/` + `infra/config/` | `LifePrismInfra` | `SqliteDatabase`（WAL、事务/保存点、显式 SQL）、SQL 迁移器、`AppPaths`（含 `isExcludedFromBackup = true`）。不包含任何业务表语义。 |
| `contexts/media/`（标准模板） | `MediaContext` | 含 `Domain` / `Application` / `Infra`；内含 `LocalBlobStore` 与 `MediaSyncTableAdapter`。**后续 `mood`、`habits`、`custom_records`、`values` 等上下文均复制此模板**，复用 `mergeLwwRow` 实现 OCP 零侵入接入同步。 |
| `contexts/diary/`（特例模板） | `DiaryContext` | 含 `Domain`（DVV 合并 + 冲突副本）/ `Application`（`DiaryService`，含幂等保存与乐观基线保护）/ `Infra`（显式 SQL 仓储 + `DiarySyncTableAdapter`）。 |
| `contexts/sync/` | `SyncContext` | `SyncEngine`、`SqliteSyncStore`（仅面向注册表与 `SyncTableAdapterProtocol` 工作，**不 import 任何业务 Context**）、游标与分批推送策略。 |
| `adapters/sync/` + 原生能力 | `LifePrismAdapters` | `SyncClient`（`PinnedTlsSession`、`HttpSyncClient`、`BonjourBrowser`、`KeychainStore`）与 iOS 原生能力适配器（`ImageIO`、`AVAssetExportSession`、`HealthKit`、`Speech`、`UserNotifications`）。 |
| `bootstrap.py` | `LifePrismBootstrap` | `AppContainer` 唯一组合根：初始化数据库与迁移、组装各 Context `Service`、将所有 `SyncTableAdapter` 注入 `SyncContext`、协调同步与凭据生命周期。 |
| `desktop/`（前端展示层） | `App/`（SwiftUI 壳） | 极薄 UI 层：按功能拆分的轻量 ViewModel + SwiftUI Views，只调用 `AppContainer` 暴露的应用服务，不直接触碰 `SQLite3`、`Keychain`、`URLSession` 或底层迁移。 |

---

## 三、当前 MVP 中可保留复用的核心资产

本次 MVP 已通过多轮对抗审查（含 `gpt-6.2-sol high` 审计与 Xcode 16 云端打包校验），重构为正式架构时**无需推倒重写算法与安全细节**，可直接按层拆分迁入对应 Target：

- **直接迁入 `LifePrismShared`**：`Types.swift`、`VersionVector.swift`、`CanonicalJSON.swift`、跨端黄金测试 [GoldenFixturesTests.swift](Packages/LifePrismSyncCore/Tests/LifePrismSyncCoreTests/GoldenFixturesTests.swift)（锁定与 `contracts/fixtures/sync_canonical_v1.json` 逐字节一致）。
- **直接迁入 `LifePrismInfra`**：`SqliteDatabase.swift`（WAL、显式 SQL、语句生命周期护栏、溢出保护）、备份排除逻辑。
- **按上下文拆分迁入**：
  - `DiaryModels.swift` + 日记 SQL → `DiaryContext`；
  - `MediaModels.swift` + `LocalBlobStore.swift`（流式验签与坏文件自愈）+ 媒体 SQL → `MediaContext`；
  - `SyncModels.swift` + `SyncEngine.swift`（非重入锁、8 MiB 切批推送、分片续传）→ `SyncContext`（并将硬编码三表替换为 `SyncTableAdapterProtocol` 注册表）；
  - `PinnedTlsSession.swift`（DER SHA-256 固定 + 流式限长）、`BonjourBrowser.swift`、`KeychainStore.swift`、`ImageCompressor` / `ImageThumbnailLoader` → `LifePrismAdapters`。

---

## 四、后续转向正式 iOS 开发的推荐步骤

1. **拆包建边界**：在 `ios/Packages/` 下按上述依赖图拆分 SwiftPM Targets，先把现有 `GoldenFixturesTests` 与 `SyncEngineTests` 迁移跑绿，用编译器锁死 `SyncContext` 不依赖业务 Context、Domain 不依赖 `SQLite3`/`SwiftUI`。
2. **OCP 化 `SyncContext`**：引入与 Windows `SyncTableAdapter` 对等的 Swift 协议与注册表，验证新增第四张测试表时无需修改 `SyncContext` 一行代码。
3. **抽出 `LifePrismBootstrap`（`AppContainer`）与各 `Application Service`**：把当前 `AppViewModel` 中的业务逻辑、存储队列与同步/凭据状态机下沉到组合根和应用层服务。
4. **按模块蓝图增量接入正式业务**：以 `MediaContext` 为标准模板依次落地自定义记录只读模板消费、习惯/情绪、ACT 价值承诺、HealthKit 与语音记录等原生能力。
