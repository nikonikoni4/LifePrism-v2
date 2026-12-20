# iOS (`ios/`)

Native iOS client (`SwiftUI` + local `SQLite`). Open this directory directly in Xcode on macOS.

## Architecture & Module Boundaries

`ios/Packages/LifePrismCore/` mirrors the Windows Modular Monolith + Hexagonal Architecture (`backend/src/lifeprism/`) with **SwiftPM multi-target compile-time dependency boundaries** (13 library targets + 1 test target):

- `LifePrismShared`: Pure primitives (`Types`, UTC/HLC, UUIDv7, `VersionVector`, RFC 8785 `CanonicalJSON`, `SyncRow`, `mergeLwwRow`, table-agnostic OCC types, shared protocols, `SyncCoreError`). Zero dependencies on `SQLite3`, `Network`, `Security`, `SwiftUI`, `UIKit`.
- `LifePrismInfra`: Explicit-SQL `SqliteDatabase` (WAL + nested SAVEPOINTs), migrations v1–v9 (16 synced tables with zero SQLite `FOREIGN KEY`s + local-only chat/preference/cursor tables), `SqliteSyncTableAdapterProtocol` / `SqliteBlobReferenceProviderProtocol` / `SqliteSyncPostHookProtocol`, `LocalBlobStore`, `LifePrismDataPaths` (`isExcludedFromBackup = true`).
- `SyncContext`: OCP `SqliteSyncStore` + `SyncEngine` (k-way bounded pagination, atomic batch apply, post-commit hooks, dual-partition blob sync). Depends ONLY on `LifePrismShared` and `LifePrismInfra` — **never imports any business context**.
- **8 Mutually Isolated Business Contexts** (each depends ONLY on `LifePrismShared` + `LifePrismInfra`):
  - `DiaryContext` (`diary`, `diary_conflict_copies`)
  - `MediaContext` (`media_attachments`)
  - `MoodContext` (`mood_entries`, `mood_words`, `mood_factors`)
  - `ValuesContext` (`core_values`, `value_scenarios`, `value_filaments`, `commitments`)
  - `RecordsContext` (`custom_record_types`, `custom_records`, read-only schema + deleted-type fallback)
  - `ActivityContext` (`window_activity`, `activity_categories`, `activity_labels`, strictly read-only from Windows)
  - `ChatContext` (`chat_session_files`, bidirectional `myagent` JSONL v1 journal, `SessionFilesManager`, `ChatService`)
  - `ReportContext` (pure read-only cross-table aggregation)
- `LifePrismAdapters`: TLS leaf DER SHA-256 pinning (`PinnedTlsSession`), `NWBrowser` Bonjour discovery, Keychain stores (pairing + BYOK LLM API keys), `ByokLlmClient` (OpenAI + Anthropic SSE), `AudioVoiceRecorder` (recording + RMS metering), `ImageUtilities`.
- `LifePrismBootstrap`: Single composition root (`AppContainer`, `RoutedSyncBlobStore`, `HomeLayoutStore`).

## Local Boundaries

- Offline-first: all core daily flows work with Windows powered off.
- Do NOT expose custom record field-schema editing on iOS (consume schemas synced from Windows; soft-deleted types fall back to read-only view/delete).
- Do NOT seed default `activity_categories` or `quick-note` custom record types on iOS; `window_activity` / `activity_categories` / `activity_labels` are strictly read-only on iOS.
- BYOK LLM API keys stay strictly in iOS Keychain and are never written to SQLite or synced.
- Keep `App/` thin: call `AppContainer` services only; never access `SQLite3`, `Keychain`, or `URLSession` directly in SwiftUI Views.

## Layout

- `Packages/LifePrismCore/`: Multi-target Swift package implementing all 16 synced tables, 8 contexts, adapters, bootstrap, and cross-platform contract XCTests.
- `App/`: SwiftUI iOS 16+ client wired to `AppContainer`.
- `project.yml`: XcodeGen specification (generates `LifePrism.xcodeproj` on macOS).

## Commands

Run on macOS (or via `.github/workflows/ci.yml` / `.github/workflows/ios-build.yml`):

```bash
cd ios/Packages/LifePrismCore && swift test --verbose
cd ios && xcodegen generate
cd ios && xcodebuild -project LifePrism.xcodeproj -scheme LifePrism -sdk iphoneos -destination "generic/platform=iOS" -configuration Release CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```
