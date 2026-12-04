import SwiftUI

@main
struct MonoHuiKitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appDelegate.appState)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 1000, height: 800)
        .windowStyle(.hiddenTitleBar)
        // 去掉「文件 > 新建窗口」：这个 App 只有一个主窗口，
        // WindowGroup 默认允许 ⌘N 再开一个，开出来就是两份一模一样的界面。
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
