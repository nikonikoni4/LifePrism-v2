import SwiftUI

@main
struct LifePrismApp: App {
    @StateObject private var store = AppStore()
    @StateObject private var voice = VoiceOverlayController()

    var body: some Scene {
        WindowGroup {
            RootTabView(store: store, voice: voice)
        }
        .backgroundTask(.appRefresh("com.lifeprism.app.sync")) {
            await store.objectStorage?.poll(active: true)
            await store.scheduleStorageRefresh()
        }
    }
}
