# iOS (`ios/`)

Native iOS client (`SwiftUI` + local `SQLite`). Open this directory directly in Xcode on macOS.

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
