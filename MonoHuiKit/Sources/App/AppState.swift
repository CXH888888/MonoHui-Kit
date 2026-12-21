import Foundation
import Observation
import SwiftUI

/// 「打开某页面并带入文件」的一次性通道（圆环菜单等外部入口使用）。
/// 目标页面消费后置空；与 preloadedURLs（弹窗/启动参数）分开，避免跨页面串台。
struct PageInjection: Equatable {
    let item: SidebarItem
    let urls: [URL]
}

@Observable
final class AppState {
    var preloadedURLs: [URL] = []
    var module: String = ""
    var moduleArgs: [String: String] = [:]
    /// 菜单栏功能项点击后记录目标页面，MainSplitView 挂载/刷新时消费
    var pendingSidebarItem: SidebarItem?
    /// 圆环菜单打开页面时带入的访达选中文件，目标页面消费后置空
    var pendingInjection: PageInjection?
    var selectedFormat: CompressionFormat = .jpeg {
        didSet { UserDefaults.standard.set(selectedFormat.rawValue, forKey: "format") }
    }
    var selectedQuality: QualityLevel = .high {
        didSet { UserDefaults.standard.set(selectedQuality.rawValue, forKey: "quality") }
    }
    var keepOriginalFormat: Bool = true {
        didSet { UserDefaults.standard.set(keepOriginalFormat, forKey: "keepOriginalFormat") }
    }

    // 快速压缩独立参数（右键"图片·快速压缩"使用，与主界面分离）
    var quickQuality: QualityLevel = .high {
        didSet { UserDefaults.standard.set(quickQuality.rawValue, forKey: "quickQuality") }
    }
    var quickFormat: CompressionFormat = .jpeg {
        didSet { UserDefaults.standard.set(quickFormat.rawValue, forKey: "quickFormat") }
    }
    var quickKeepOriginal: Bool = true {
        didSet { UserDefaults.standard.set(quickKeepOriginal, forKey: "quickKeepOriginal") }
    }

    /// 已压缩产物跳过开关（图片、视频、快速压缩共用同一份设置）。
    /// 关掉后不再按文件名识别，行为回到改造前——用于确实需要对产物再压一档的场景。
    var skipCompressedOutputs: Bool = true {
        didSet { UserDefaults.standard.set(skipCompressedOutputs, forKey: "skipCompressedOutputs") }
    }

    // 视频压缩参数
    var videoQuality: VideoQuality = .balanced {
        didSet { UserDefaults.standard.set(videoQuality.rawValue, forKey: "videoQuality") }
    }
    var videoResolution: VideoResolution = .original {
        didSet { UserDefaults.standard.set(videoResolution.rawValue, forKey: "videoResolution") }
    }
    var videoCodec: VideoCodec = .h264 {
        didSet { UserDefaults.standard.set(videoCodec.rawValue, forKey: "videoCodec") }
    }

    // 全局快捷键开关。启用后 App 驻留菜单栏，监听全局热键。
    var hotKeyEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(hotKeyEnabled, forKey: "hotkey_enabled")
            applyHotKeyEnabled()
        }
    }

    init() {
        // 必须在读取任何 UserDefaults / 初始化 AppLog 之前完成旧版迁移
        LegacyMigration.runIfNeeded()

        UserDefaults.standard.register(defaults: [
            "quality": QualityLevel.high.rawValue,
            "format": CompressionFormat.jpeg.rawValue,
            "keepOriginalFormat": true,
            "quickQuality": QualityLevel.high.rawValue,
            "quickFormat": CompressionFormat.jpeg.rawValue,
            "quickKeepOriginal": true,
            "skipCompressedOutputs": true,
            "videoQuality": VideoQuality.balanced.rawValue,
            "videoResolution": VideoResolution.original.rawValue,
            "videoCodec": VideoCodec.h264.rawValue
        ])
        if let raw = UserDefaults.standard.string(forKey: "format"),
           let fmt = CompressionFormat(rawValue: raw) {
            selectedFormat = fmt
        }
        if let raw = UserDefaults.standard.string(forKey: "quality"),
           let ql = QualityLevel(rawValue: raw) {
            selectedQuality = ql
        }
        keepOriginalFormat = UserDefaults.standard.object(forKey: "keepOriginalFormat") as? Bool ?? true

        if let raw = UserDefaults.standard.string(forKey: "quickFormat"),
           let fmt = CompressionFormat(rawValue: raw) {
            quickFormat = fmt
        }
        if let raw = UserDefaults.standard.string(forKey: "quickQuality"),
           let ql = QualityLevel(rawValue: raw) {
            quickQuality = ql
        }
        quickKeepOriginal = UserDefaults.standard.object(forKey: "quickKeepOriginal") as? Bool ?? true
        skipCompressedOutputs = UserDefaults.standard.object(forKey: "skipCompressedOutputs") as? Bool ?? true

        if let raw = UserDefaults.standard.string(forKey: "videoQuality"),
           let value = VideoQuality(rawValue: raw) { videoQuality = value }
        if let raw = UserDefaults.standard.string(forKey: "videoResolution"),
           let value = VideoResolution(rawValue: raw) { videoResolution = value }
        if let raw = UserDefaults.standard.string(forKey: "videoCodec"),
           let value = VideoCodec(rawValue: raw) { videoCodec = value }

        // 注意：hotKeyEnabled 在 AppDelegate.applicationDidFinishLaunching 中按需启用，
        // 不在 init 里启用——避免服务菜单触发（即用即走）时也意外驻留。
        hotKeyEnabled = UserDefaults.standard.object(forKey: "hotkey_enabled") as? Bool ?? false

        // 提前解析启动参数，确保 ContentView 第一次渲染时就能拿到正确的 module/mode
        parseLaunchArgs()
    }

    /// 应用快捷键启用状态：注册/注销热键 + 菜单栏图标
    /// 激活策略（regular/accessory）由窗口生命周期管理，不在此处切换：
    /// - 主窗口打开时保持 regular（Dock 有图标）
    /// - 主窗口关闭时若热键启用则切 accessory（Dock 隐藏，菜单栏常驻）
    func applyHotKeyEnabled() {
        AppLog.shared.log("applyHotKeyEnabled hotKeyEnabled=\(hotKeyEnabled) module=\(module)", category: "App")
        if hotKeyEnabled {
            // 启用 Finder 激活/失活监听：Finder 激活时注册全部热键，其他 App 激活时只保留全局热键
            HotKeyManager.shared.installFinderWatcher()
            HotKeyManager.shared.refreshForFrontmostApp()
            StatusBarController.shared.show()
        } else {
            HotKeyManager.shared.unregisterAll()
            StatusBarController.shared.hide()
        }
        StatusBarController.shared.refreshMenu()
    }

    private func parseLaunchArgs() {
        let args = Array(ProcessInfo.processInfo.arguments.dropFirst())
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--module":
                i += 1
                if i < args.count { module = args[i] }
            case "--mode":
                i += 1
                if i < args.count { moduleArgs["mode"] = args[i] }
            case "--format":
                i += 1
                if i < args.count { moduleArgs["format"] = args[i] }
            default:
                if !args[i].hasPrefix("-") {
                    let url = URL(fileURLWithPath: args[i])
                    if FileManager.default.fileExists(atPath: url.path) {
                        preloadedURLs.append(url)
                    }
                }
            }
            i += 1
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()

    /// 全局共享引用。SwiftUI 用 @NSApplicationDelegateAdaptor 时，
    /// NSApp.delegate 不是 AppDelegate 类型，无法用 NSApp.delegate as? AppDelegate 获取。
    /// 这里在初始化时赋值给 shared，便于 HotKeyDispatcher 等非 UI 代码访问 AppState。
    static weak var shared: AppDelegate?

    /// 标记本进程是否由服务菜单启动（即用即走）。
    /// - true：本进程是 macOS 为服务菜单新启动的，弹窗完成后必须 terminate
    /// - false：本进程是用户主动启动的主进程（常驻），弹窗完成后关窗口回 accessory
    /// 注意：快捷键触发时 HotKeyDispatcher 也会设置 appState.module，但那是运行时设置，
    /// 不影响此标志——此标志只在 applicationDidFinishLaunching 时根据初始 module 判断。
    var isLaunchedByServiceMenu: Bool = false

    /// 调试自测进程（--selftest-*）：退出时不做中转站清理，避免影响正在运行的主进程
    var isSelfTest: Bool = false

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let module = appState.module
        let moduleArgs = appState.moduleArgs
        let urls = appState.preloadedURLs

        // 记录是否由服务菜单启动：启动时 module 已通过命令行参数设置
        isLaunchedByServiceMenu = !module.isEmpty

        AppLog.shared.log("App 启动 module=\(module) args=\(moduleArgs) urls=\(urls.count) hotKeyEnabled=\(appState.hotKeyEnabled) isLaunchedByServiceMenu=\(isLaunchedByServiceMenu)", category: "App")

        // 主线程卡顿记录：常驻主进程才需要（服务菜单进程即用即走，记了也没人看）
        if !isLaunchedByServiceMenu {
            MainThreadWatchdog.shared.start()
        }

        // --install / --uninstall 在 parseLaunchArgs 中未处理，这里单独检查
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--install") {
            NSApp.setActivationPolicy(.prohibited)
            do {
                try ServiceMenuInstaller.install(actions: ModuleRegistry.allActions)
                print("✅ 服务菜单已启用")
            } catch {
                print("❌ 服务菜单安装失败：\(error.localizedDescription)")
                AppLog.shared.log("服务菜单安装失败：\(error)", category: "Service", level: .error)
            }
            NSApp.terminate(nil)
            return
        }
        if args.contains("--uninstall") {
            NSApp.setActivationPolicy(.prohibited)
            do {
                try ServiceMenuInstaller.uninstall(actions: ModuleRegistry.allActions)
                print("✅ 服务菜单已禁用")
            } catch {
                print("❌ 服务菜单移除失败：\(error.localizedDescription)")
                AppLog.shared.log("服务菜单移除失败：\(error)", category: "Service", level: .error)
            }
            NSApp.terminate(nil)
            return
        }

        // 调试入口：调色板变色预检自测。
        // 用法：MonoHuiKit --selftest-palette <图片路径>...（按中 / 最高两档各跑一次，打印指标与判定）
        if let paletteIndex = args.firstIndex(of: "--selftest-palette") {
            isSelfTest = true
            NSApp.setActivationPolicy(.prohibited)
            let paths = args[(paletteIndex + 1)...].filter {
                !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0)
            }
            Task {
                let resolver = ToolResolver()
                let requests = paths.compactMap { path -> PaletteRiskCheckRequest? in
                    let url = URL(fileURLWithPath: path)
                    let item = ImageItem(url: url)
                    guard let fmt = item.estimatedFormat,
                          PaletteRiskDetector.needsCheck(target: fmt, quality: .medium) else { return nil }
                    return PaletteRiskCheckRequest(itemID: item.id, url: url, target: fmt)
                }
                for level in [QualityLevel.medium, .highest] {
                    let started = Date()
                    let risks = await PaletteRiskDetector.checkAll(
                        requests: requests, quality: level, toolResolver: resolver)
                    let elapsed = String(format: "%.2fs", Date().timeIntervalSince(started))
                    for risk in risks {
                        print("[palette] \(level.shortLabel) \(risk.fileName): risky=\(risk.isRisky) \(risk.metricsText)")
                    }
                    print("[palette] \(level.shortLabel) 共 \(risks.count) 张，耗时 \(elapsed)")
                }
                NSApp.terminate(nil)
            }
            return
        }

        // 调试入口：快速压缩整链路自测（不走服务菜单转发，直接在本进程执行，便于验证新代码）。
        // 用法：MonoHuiKit --selftest-quick <图片路径>...（可配合 -paletteRiskChoice jpeg 预置记住的选择）
        if let quickIndex = args.firstIndex(of: "--selftest-quick") {
            isSelfTest = true
            NSApp.setActivationPolicy(.prohibited)
            let paths = args[(quickIndex + 1)...].filter {
                !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0)
            }
            Task {
                await HotKeyDispatcher.shared.runQuickCompress(urls: paths.map { URL(fileURLWithPath: $0) })
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                NSApp.terminate(nil)
            }
            return
        }

        // 调试入口：窗口去重自测。
        // 关掉全部主窗口 → 用 /usr/bin/open 触发一次真实的 reopen → 统计可见主窗口数。
        // 正常结果应为 1。用于验证「关闭主窗口后点 Dock / 菜单栏会不会开出两个窗口」。
        if args.contains("--selftest-window") {
            scheduleWindowSelfTest()
        }

        // 服务菜单启动的新进程：如果主进程已运行，转发请求并退出，避免多进程冲突
        if isLaunchedByServiceMenu {
            if ServiceBridge.tryForwardToMain(module: module, args: moduleArgs, urls: urls) {
                // 已转发给主进程，本进程退出
                NSApp.terminate(nil)
                return
            }
            // 主进程没运行，本进程自己处理（即用即走模式）
            AppLog.shared.log("主进程未运行，本进程自行处理请求", category: "Service")
        }

        // --install / --uninstall 已在前面处理

        if module == "compress" && moduleArgs["mode"] == "quick" {
            NSApp.setActivationPolicy(.prohibited)
            Task {
                // 通知授权不阻塞压缩启动：后台请求，HUD 立刻出现
                Task.detached(priority: .utility) { await AppNotification.requestAuthorization() }
                await HotKeyDispatcher.shared.runQuickCompress(urls: urls)
                await Self.waitForResultWindowIfNeeded()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { NSApp.terminate(nil) }
            }
        } else if module == "video" && moduleArgs["mode"] == "quick" {
            NSApp.setActivationPolicy(.prohibited)
            Task {
                Task.detached(priority: .utility) { await AppNotification.requestAuthorization() }
                await HotKeyDispatcher.shared.runQuickVideoCompress(urls: urls)
                await Self.waitForResultWindowIfNeeded()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { NSApp.terminate(nil) }
            }
        } else if module == "radial" && moduleArgs["mode"] == "preview" {
            // 调试/演示入口：在光标处展示圆环 3 秒后退出，不执行任何动作
            NSApp.setActivationPolicy(.prohibited)
            Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                await MainActor.run { RadialMenuController.shared.preview() }
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                await MainActor.run { NSApp.terminate(nil) }
            }
        } else if module == "datefolder" && moduleArgs["mode"] == "interactive" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            Task { await AppNotification.requestAuthorization() }
        } else if module == "datefolder" {
            NSApp.setActivationPolicy(.prohibited)
            let format = moduleArgs["format"] ?? "yyMMdd"
            DateFolderEngine.run(urls: urls, format: format)
            Task {
                await AppNotification.requestAuthorization()
                let prefix = UserDefaults.standard.string(forKey: "datefolder_prefix") ?? ""
                let suffix = UserDefaults.standard.string(forKey: "datefolder_suffix") ?? "-"
                let name = DateFolderEngine.formatName(format: format, prefix: prefix, suffix: suffix)
                AppNotification.send(title: "文件夹已创建", body: name)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { NSApp.terminate(nil) }
            }
        } else if module == "compress" && moduleArgs["mode"] == "interactive" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            Task { await AppNotification.requestAuthorization() }
        }

        let launchedByService = isLaunchedByServiceMenu
        // 登录项自启：无「打开」AppleEvent 且开启了热键常驻 → 只驻留菜单栏，不弹主窗口
        // SMAppService.mainApp 自启不会携带打开事件（Dock/启动台/`open -a` 都会带 kAEOpenApplication）
        let isLoginAutoLaunch = module.isEmpty
            && appState.hotKeyEnabled
            && NSAppleEventManager.shared().currentAppleEvent == nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            // 交互弹窗模式：把弹窗窗口置顶 + 居中
            let isInteractive = (module == "compress" && moduleArgs["mode"] == "interactive")
                || (module == "datefolder" && moduleArgs["mode"] == "interactive")
            if isInteractive {
                if launchedByService {
                    // 服务菜单新进程：主窗口就是弹窗（ContentView 根据 module 显示弹窗视图），无 identifier。
                    // 这里只能抬一类窗口：优先独立弹窗窗口，没有才动主窗口——
                    // 之前无条件遍历所有窗口，会把「独立弹窗 + 主窗口」一起抬成 screenSaver，看起来就是两个弹窗。
                    let popups = NSApplication.shared.windows.filter {
                        $0.identifier?.rawValue == "InteractivePopup"
                    }
                    let targets = popups.isEmpty
                        ? NSApplication.shared.windows.filter { $0.level == .normal }
                        : popups
                    for window in targets {
                        window.center()
                        window.level = .screenSaver
                        window.makeKeyAndOrderFront(nil)
                    }
                } else {
                    // 主进程已驻留：只动独立弹窗窗口（identifier=InteractivePopup），不动主窗口
                    for window in NSApplication.shared.windows where window.identifier?.rawValue == "InteractivePopup" {
                        window.center()
                        window.level = .screenSaver
                        window.makeKeyAndOrderFront(nil)
                    }
                }
            }
            // 登录项自启：关掉 WindowGroup 默认弹出的主窗口，驻留菜单栏，不抢占前台。
            // 不能只在这里关一次：冷启动时 SwiftUI 的 WindowGroup 窗口常常晚于
            // didFinishLaunching 才建出来，+0.1s 这一轮会关空，窗口随后照样出现。
            // 所以进入一个短抑制期，期间任何主窗口一出现就关掉（见 beginLoginWindowSuppression）。
            if isLoginAutoLaunch {
                self.beginLoginWindowSuppression()
                return
            }
            NSApp.activate(ignoringOtherApps: true)
        }

        // 恢复快捷键常驻状态：仅当非服务菜单触发（module 为空）时
        // 服务菜单触发（module 非空）时保持即用即走，不启用常驻
        if module.isEmpty && appState.hotKeyEnabled {
            appState.applyHotKeyEnabled()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification,
            object: nil
        )

        // 监听窗口成为 key：设置主窗口 hidesOnDeactivate = false
        // SwiftUI WindowGroup 主窗口默认 hidesOnDeactivate 可能在 accessory 模式下为 true，
        // 导致切到其他 app 时主窗口消失。手动设置 false 确保主窗口常驻。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )

        // 监听菜单栏功能项点击：打开主窗口并跳转对应页面
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openSidebarItemFromStatusBar(_:)),
            name: .openSidebarItemFromStatusBar,
            object: nil
        )

        // 主进程订阅服务菜单转发通知：服务菜单新进程把请求转发过来，由主进程处理
        ServiceBridge.subscribe { [weak self] module, args, urls in
            guard let self = self else { return }
            self.handleServiceBridgeRequest(module: module, args: args, urls: urls)
        }

        // 改名后服务菜单 workflow 里仍指向旧可执行文件，主进程启动时自动修复一次
        if !isLaunchedByServiceMenu {
            ServiceMenuInstaller.repairIfNeeded(actions: ModuleRegistry.allActions)
        }

        // 恢复中转站面板：仅当非服务菜单触发（module 为空）且用户已启用时
        if module.isEmpty {
            let shelfEnabled = UserDefaults.standard.object(forKey: "shelf_enabled") as? Bool ?? false
            if shelfEnabled {
                ShelfPanelController.shared.enable()
                AppLog.shared.log("中转站面板已恢复", category: "Shelf")
            }
        }

        // 启动收尾：SwiftUI 的 WindowGroup 窗口通常在 1 秒内建好，
        // 这里再扫一次，确保屏上只有一个主窗口（登录自启时抑制期未过，会自动跳过）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.enforceSingleMainWindow()
        }
    }

    // MARK: - 登录自启的窗口抑制

    /// 抑制期内不显示主窗口。nil 表示不在抑制期。
    private var suppressMainWindowUntil: Date?
    private var suppressTimer: Timer?

    /// 登录项自启后进入 3 秒抑制期。
    ///
    /// 需要抑制期而不是「关一次窗口」的两个原因：
    /// 1. SwiftUI 的 WindowGroup 窗口在冷启动时常常晚于 didFinishLaunching 才建出来，
    ///    在 +0.1s 关一轮会关空，窗口随后自己冒出来——观感就是「开机自动弹主窗口」。
    /// 2. 系统在登录时还会补发 reopen，走 applicationShouldHandleReopen → showMainWindow。
    ///    此时 SwiftUI 的窗口可能尚未 isVisible，findMainWindow 找不到就新建一个，
    ///    结果是 SwiftUI 一个窗口 + 代码新建一个窗口 = 开机看到两个窗口。
    ///
    /// 用定时轮询而不是窗口通知：AppKit 没有「窗口上屏」的公开通知，
    /// 轮询 0.15s 一次代价可忽略，且能稳定覆盖 SwiftUI 迟到的窗口。
    private func beginLoginWindowSuppression() {
        NSApp.setActivationPolicy(.accessory)
        suppressMainWindowUntil = Date().addingTimeInterval(3)
        closeNormalLevelWindows()

        suppressTimer?.invalidate()
        suppressTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            guard let until = self.suppressMainWindowUntil, Date() < until else {
                timer.invalidate()
                self.suppressTimer = nil
                self.suppressMainWindowUntil = nil
                AppLog.shared.log("登录自启抑制期结束（后续可正常唤起主窗口）", category: "App")
                return
            }
            self.closeNormalLevelWindows()
        }
    }

    /// 关闭所有 normal 层窗口（主窗口）。中转站面板 / 横条 / 交互弹窗层级不同，不受影响。
    private func closeNormalLevelWindows() {
        for window in NSApplication.shared.windows where window.level == .normal {
            window.close()
        }
    }

    // MARK: - 窗口去重自测（--selftest-window）

    /// 复现「主窗口全关 → 再次唤起」这条最容易出现重复窗口的路径，并统计结果。
    private func scheduleWindowSelfTest() {
        AppLog.shared.log("[Selftest] 开始窗口去重自测", category: "App")
        // 直接执行二进制时没有 AppleEvent，会被当成登录自启进入抑制期；
        // 自测要测的是 reopen 路径，先把抑制状态清掉。
        suppressMainWindowUntil = nil
        suppressTimer?.invalidate()
        suppressTimer = nil
        NSApp.setActivationPolicy(.regular)

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            self.closeNormalLevelWindows()
            AppLog.shared.log("[Selftest] 已关闭全部主窗口，0.6s 后连续唤起两次", category: "App")

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.showMainWindow()
                AppLog.shared.log("[Selftest] 第一次唤起完成", category: "App")

                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    self.showMainWindow()
                    AppLog.shared.log("[Selftest] 第二次唤起完成，等待 1.5s 后统计", category: "App")

                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        let visible = self.mainWindowCandidates().filter { $0.isVisible }
                        AppLog.shared.log(
                            "[Selftest] 连续唤起两次后可见主窗口数量 = \(visible.count)（期望 1）",
                            category: "App",
                            level: visible.count == 1 ? .success : .error
                        )
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                    }
                }
            }
        }
    }

    /// 服务菜单转发来的请求（主进程收到后调 HotKeyDispatcher）
    private func handleServiceBridgeRequest(module: String, args: [String: String], urls: [URL]) {
        AppLog.shared.log("处理转发请求 module=\(module) args=\(args) urls=\(urls.count)", category: "Service")
        let actionId: HotKeyActionId
        switch (module, args["mode"]) {
        case ("compress", "quick"):
            actionId = .compressQuick
        case ("compress", "interactive"):
            actionId = .compressInteractive
        case ("video", "quick"):
            actionId = .videoQuick
        case ("datefolder", "interactive"):
            actionId = .datefolderInteractive
        case ("quickrename", "interactive"):
            actionId = .quickRename
        case ("quickrenamebatch", "interactive"):
            actionId = .quickRename
        default:
            AppLog.shared.log("未知的转发请求 module=\(module) args=\(args)", category: "Service", level: .warn)
            return
        }
        // 把 urls 设置到 state，HotKeyDispatcher 会读取 FinderSelection，但这里我们直接用转发来的 urls
        appState.preloadedURLs = urls
        // 通过 HotKeyDispatcher 触发对应动作
        Task { @MainActor in
            // 对于 compressQuick，HotKeyDispatcher 会再读 FinderSelection，可能读不到（因为 Finder 不在前台）
            // 所以直接调用内部逻辑
            switch actionId {
            case .compressQuick:
                HotKeyDispatcher.shared.dispatchQuickWithUrls(urls: urls)
            case .videoQuick:
                HotKeyDispatcher.shared.dispatchVideoQuickWithUrls(urls: urls)
            default:
                // compressInteractive / datefolderInteractive：直接弹窗，用转发来的 urls
                HotKeyDispatcher.shared.dispatchInteractiveWithUrls(urls: urls, actionId: actionId)
            }
        }
    }

    /// 服务菜单即用即走模式下，若压缩失败弹出了结果窗口，先等用户看完再退出进程
    private static func waitForResultWindowIfNeeded() async {
        let showing = await MainActor.run { CompressionResultWindowController.shared.isShowing }
        guard showing else { return }
        await MainActor.run {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
        while true {
            let stillShowing = await MainActor.run {
                CompressionResultWindowController.shared.isShowing
            }
            if !stillShowing { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    /// 打开主窗口并切到指定功能页（圆环菜单等外部入口使用）
    func openModule(_ item: SidebarItem, urls: [URL] = []) {
        appState.preloadedURLs = urls
        // 页面已挂载时 onAppear 不会再触发，靠这个一次性通道把文件送进去
        appState.pendingInjection = urls.isEmpty ? nil : PageInjection(item: item, urls: urls)
        appState.module = ""
        appState.moduleArgs = [:]
        appState.pendingSidebarItem = item
        showMainWindow()
    }

    /// 点击 Dock 图标 / 启动台重新打开 App 时：确保主窗口出现。
    /// 系统默认只激活「已有窗口」——中转站面板（常驻 NSPanel）存在时被判定为已有窗口，
    /// 不会新建主窗口，表现为 Dock 只亮点、无窗口可唤起。这里显式查找/新建主窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 交互弹窗显示中不重置 module，避免打断正在进行的操作
        let hasPopup = NSApp.windows.contains { $0.identifier?.rawValue == "InteractivePopup" && $0.isVisible }
        if !hasPopup {
            appState.preloadedURLs = []
            appState.module = ""
            appState.moduleArgs = [:]
        }
        showMainWindow(waitForSwiftUI: true)
        return true
    }

    @objc private func openSidebarItemFromStatusBar(_ note: Notification) {
        let raw = note.userInfo?["item"] as? String ?? ""
        guard let item = SidebarItem(rawValue: raw) else { return }
        appState.preloadedURLs = []
        appState.module = ""
        appState.moduleArgs = [:]
        appState.pendingSidebarItem = item
        showMainWindow()
    }

    /// AppDelegate 兜底创建的主窗口标识。用来和 SwiftUI WindowGroup 的窗口区分——
    /// 两者同时在屏上，就是用户看到的「两个主窗口」。
    private static let fallbackWindowID = "MainWindowFallback"

    /// 激活 App 并显示主窗口：已有则置前（含最小化还原），没有则新建
    ///
    /// - Parameter waitForSwiftUI: 仅系统 reopen（`open -a` / 点 Dock）需要等 SwiftUI 的
    ///   WindowGroup 补建窗口；App 内部调用（圆环「格式转化」、菜单栏入口等）不会触发
    ///   SwiftUI 建窗，空等 6 帧（0.72s）只会让窗口晚出现将近一秒。
    private func showMainWindow(waitForSwiftUI: Bool = false) {
        // 登录自启的抑制期内忽略一切「显示主窗口」请求（含系统补发的 reopen），
        // 否则会与 SwiftUI 自己创建的窗口叠成两个。
        if let until = suppressMainWindowUntil, Date() < until {
            AppLog.shared.log("登录自启抑制期内忽略主窗口请求", category: "App")
            return
        }

        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        if let window = findMainWindow() {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            enforceSingleMainWindow()
            return
        }

        if !waitForSwiftUI {
            AppLog.shared.log("无可用主窗口，立即创建", category: "App")
            createMainWindow()
            return
        }

        // 一个主窗口都没有时**不能立刻新建**。
        // `open -a` / 点 Dock 图标触发的是 kAEOpenApplication，SwiftUI 的 WindowGroup
        // 收到同一次事件后也会补建一个窗口，它和这里谁先谁后没有任何保证。
        // 先让出几帧给 SwiftUI，等不到再自己兜底——否则就是两个窗口。
        requestMainWindowCreation(retries: 6)
    }

    /// 等 SwiftUI 把 WindowGroup 的窗口建出来；超时仍没有才由 AppDelegate 兜底创建。
    private func requestMainWindowCreation(retries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            if let window = self.findMainWindow() {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                self.enforceSingleMainWindow()
                return
            }
            if retries > 0 {
                self.requestMainWindowCreation(retries: retries - 1)
            } else {
                AppLog.shared.log("SwiftUI 未创建主窗口，由 AppDelegate 兜底创建", category: "App")
                self.createMainWindow()
            }
        }
    }

    /// 所有「主窗口候选」：normal 层级，排除中转站面板 / 横条 / 交互弹窗
    private func mainWindowCandidates() -> [NSWindow] {
        NSApp.windows.filter { window in
            guard window.level == .normal else { return false }
            let id = window.identifier?.rawValue ?? ""
            return id != "ShelfPanel" && id != "ShelfMinimizedPanel" && id != "InteractivePopup"
        }
    }

    /// 查找主窗口：normal 层级，排除中转站面板/横条/交互弹窗。
    ///
    /// 优先返回可见（或最小化到 Dock）的；一个都没有时**退而复用已存在但尚未显示的主窗口**，
    /// 而不是直接判定「没有主窗口」。冷启动/登录自启时 SwiftUI 的 WindowGroup 窗口
    /// 往往已经建好但还没 orderFront，`isVisible` 仍是 false；旧实现会因此再建一个，
    /// 等 SwiftUI 那个显示出来就变成两个窗口。
    private func findMainWindow() -> NSWindow? {
        let candidates = mainWindowCandidates()
        return candidates.first { $0.isVisible || $0.isMiniaturized } ?? candidates.first
    }

    /// 强制「同一时刻最多一个主窗口」。
    ///
    /// SwiftUI 的 WindowGroup 与 AppDelegate 的兜底创建是两个独立来源，时序上无法完全排除
    /// 同时各建一个。这里在窗口成为 key、兜底创建之后各扫一次，多出来的直接关掉。
    /// 只在常驻主进程执行——服务菜单进程的「主窗口」其实是弹窗，不能动。
    private func enforceSingleMainWindow() {
        guard !isLaunchedByServiceMenu else { return }
        if let until = suppressMainWindowUntil, Date() < until { return }

        let windows = mainWindowCandidates().filter { $0.isVisible || $0.isMiniaturized }
        guard windows.count > 1 else { return }

        // 保留优先级：当前 key 的 → SwiftUI 自己创建的（无兜底标记）→ 第一个
        let keeper = windows.first { $0.isKeyWindow }
            ?? windows.first { $0.identifier?.rawValue != Self.fallbackWindowID }
            ?? windows[0]
        for window in windows where window !== keeper {
            AppLog.shared.log("关闭重复主窗口（保留 \(keeper.identifier?.rawValue ?? "SwiftUI-WindowGroup")）", category: "App")
            window.close()
        }
    }

    private func createMainWindow() {
        let hosting = NSHostingController(rootView: ContentView().environment(appState))
        let window = NSWindow(contentViewController: hosting)
        window.identifier = NSUserInterfaceItemIdentifier(Self.fallbackWindowID)
        window.setContentSize(NSSize(width: 1000, height: 800))
        window.styleMask = [.titled, .fullSizeContentView, .closable, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // 不参与窗口状态恢复：重启后由系统恢复出来的窗口会和 WindowGroup 新建的那个重复
        window.isRestorable = false
        window.center()
        window.makeKeyAndOrderFront(nil)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.enforceSingleMainWindow()
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow else { return }

        if closingWindow.level == .screenSaver {
            // 弹窗窗口关闭：服务菜单进程 terminate / 主进程重置状态
            if isLaunchedByServiceMenu {
                AppLog.shared.log("服务菜单进程关窗口 → terminate", category: "App")
                NSApp.terminate(nil)
            } else {
                AppLog.shared.log("常驻主进程关弹窗 → 重置状态（保持 accessory）", category: "App")
                appState.preloadedURLs = []
                appState.module = ""
                appState.moduleArgs = [:]
            }
            return
        }

        // 主窗口（.normal level）关闭：
        // - 热键启用：切 accessory 模式（Dock 隐藏，菜单栏常驻作为入口）
        // - 热键未启用：保持 regular（Dock 保留图标，作为再次打开入口）
        if !isLaunchedByServiceMenu && NSApp.activationPolicy() == .regular {
            if appState.hotKeyEnabled {
                AppLog.shared.log("主窗口关闭 → 切回 accessory 模式（Dock 隐藏，菜单栏保留）", category: "App")
                NSApp.setActivationPolicy(.accessory)
            } else {
                AppLog.shared.log("主窗口关闭 → 保持 regular（热键未启用，Dock 保留入口）", category: "App")
            }
        }
    }

    /// 窗口成为 key 时设置 hidesOnDeactivate = false
    /// 确保主窗口在切到其他 app 时保持显示（用户手动打开设置后不应消失）
    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let id = window.identifier?.rawValue ?? ""
        // 只处理主窗口（非 Shelf 面板/横条/弹窗）
        if id != "ShelfPanel" && id != "ShelfMinimizedPanel" && id != "InteractivePopup" && window.level == .normal {
            if window.hidesOnDeactivate {
                window.hidesOnDeactivate = false
                AppLog.shared.log("主窗口 hidesOnDeactivate 设为 false（切 app 时保持显示）", category: "App")
            }
            // 侧栏毛玻璃要采样桌面，窗口必须非不透明。
            // 等 SwiftUI 视图出现后再改，窗口会先按不透明画一帧再变透明——观感就是「打开时闪一下」。
            // 这里在窗口一成为 key 就设好，视图挂上时已经是透明的了。
            if window.isOpaque || window.backgroundColor != .clear {
                window.isOpaque = false
                window.backgroundColor = .clear
            }
            // 新窗口拿到 key 时扫一次：如果 SwiftUI 和兜底创建各建了一个，这里收掉多余的那份
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.enforceSingleMainWindow()
            }
        }
    }

    /// 防止最后一个窗口关闭时 App 自动退出（accessory 模式需要常驻）
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// App 退出时清理中转站临时文件
    func applicationWillTerminate(_ notification: Notification) {
        // 服务菜单子进程（含已转发给主进程后立刻退出的助手进程）不持有中转站状态：
        // 它看到的 items 为空，若照常清理会把主进程暂存箱里超过 5 个的文件当成孤儿移进 .history
        guard !isLaunchedByServiceMenu, !isSelfTest else { return }
        let cleanupOnExit = UserDefaults.standard.object(forKey: "shelf_cleanup_on_exit") as? Bool ?? true
        if cleanupOnExit {
            ShelfStore.shared.cleanupUnlockedOnExit()
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        DispatchQueue.main.async {
            // 服务菜单启动时（module 非空）：文件已通过命令行参数传入，
            // openFiles 可能是 macOS 重复调用，不能覆盖 preloadedURLs
            //
            // 另外两种情况必须忽略，否则会同时出现「弹窗 + 主窗口」两块界面：
            // 1) 命令行带 --module —— 说明这次是服务/快捷键唤起，界面应该是弹窗
            // 2) 已经有弹窗在屏上 —— 说明弹窗流程已经在走，别再拉主窗口
            let launchedAsService = ProcessInfo.processInfo.arguments.contains("--module")
            let popupVisible = NSApp.windows.contains {
                $0.identifier?.rawValue == "InteractivePopup" && $0.isVisible
            }
            if self.appState.module.isEmpty && !launchedAsService && !popupVisible {
                self.appState.preloadedURLs = urls
                self.appState.module = "compress"
                self.appState.moduleArgs = ["mode": "interactive"]
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}
