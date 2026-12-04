# iOS (`ios/`)

Native iOS client (`SwiftUI` + local `SQLite`). Open this directory directly in Xcode on macOS.

## Local Boundaries

- Offline-first: all core daily flows work with Windows powered off.
- Do NOT expose custom record field-schema editing on iOS (use schemas synced from Windows).
- Native capabilities live behind clean adapters: `HealthKit`, on-device `Speech`, media compression (`ImageIO` / `AVAssetExportSession`), and `UserNotifications`.

## Commands

<!-- Wire exact xcodebuild / swift test / swiftlint commands once Xcode project is initialized. -->
