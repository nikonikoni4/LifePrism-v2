import SwiftUI

struct RootTabView: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        if let fatal = vm.startupError {
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundColor(.red)
                Text("LifePrism 启动失败")
                    .font(.headline)
                Text(fatal)
                    .font(.caption.monospaced())
                    .multilineTextAlignment(.center)
                    .padding()
            }
            .padding()
        } else {
            TabView {
                DiaryListView(vm: vm)
                    .tabItem {
                        Label("日记", systemImage: "book.closed")
                    }

                SyncView(vm: vm)
                    .tabItem {
                        Label("同步", systemImage: "arrow.triangle.2.circlepath")
                    }

                PairingView(vm: vm)
                    .tabItem {
                        Label("配对", systemImage: "qrcode")
                    }

                DiagnosticsView(vm: vm)
                    .tabItem {
                        Label("日志", systemImage: "terminal")
                    }
            }
        }
    }
}
