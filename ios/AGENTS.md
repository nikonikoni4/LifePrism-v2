# iOS (`ios/`)

Native iOS client (`SwiftUI` + local `SQLite`). Open this directory directly in Xcode on macOS.

> **Current Status (Sync Verification MVP)**: The current code under `ios/` (`Packages/LifePrismSyncCore/` + `App/`) is **strictly a LAN sync verification MVP** used to test cross-platform protocol parity, TLS pinning, Bonjour discovery, and unsigned `.ipa` sideloading. It does **NOT** yet mirror the mature Windows Modular Monolith + Hexagonal architecture (`backend/src/lifeprism/`). Read [ios/README.md](README.md) first, and **do NOT pile formal business modules into the current flat MVP structure** — refactor into multi-target `Shared / Infra / Contexts (Domain-App-Infra + OCP SyncTableAdapter) / Adapters / Bootstrap` before formal iOS feature development.

## Local Boundaries

- Offline-first: all core daily flows work with Windows powered off.
- Do NOT expose custom record field-schema editing on iOS (use schemas synced from Windows).
- Native capabilities live behind clean adapters: `HealthKit`, on-device `Speech`, media compression (`ImageIO` / `AVAssetExportSession`), and `UserNotifications`.

## Layout

- `Packages/LifePrismSyncCore/`: Zero-dependency Swift package (RFC 8785 JCS, DVV/LWW merge, explicit-SQL `SQLite3`, content-addressed `LocalBlobStore`, `PinnedTlsSessionDelegate` leaf DER SHA-256 pinning, Keychain store, `NWBrowser` Bonjour discovery).
- `App/`: Minimal SwiftUI iOS 16+ test client (`Diary`, `Sync`, `Pairing`, `Diagnostics`).
- `project.yml`: XcodeGen specification (generates `LifePrism.xcodeproj` on macOS).

## Commands

Run on macOS (or via `.github/workflows/ios-build.yml`):

```bash
cd ios/Packages/LifePrismSyncCore && swift test --verbose
cd ios && xcodegen generate
cd ios && xcodebuild -project LifePrism.xcodeproj -scheme LifePrism -sdk iphoneos -destination "generic/platform=iOS" -configuration Release CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```
