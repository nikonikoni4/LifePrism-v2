import SwiftUI

@main
struct LifePrismApp: App {
    @StateObject private var store = AppStore()
    @StateObject private var voice = VoiceOverlayController()

    var body: some Scene {
        WindowGroup {
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-StorageInvitationPreview") {
                StorageInvitationPreview()
            } else {
                RootTabView(store: store, voice: voice)
            }
            #else
            RootTabView(store: store, voice: voice)
            #endif
        }
        .backgroundTask(.appRefresh("com.lifeprism.app.sync")) {
            await store.objectStorage?.poll(active: true)
            await store.scheduleStorageRefresh()
        }
    }
}
