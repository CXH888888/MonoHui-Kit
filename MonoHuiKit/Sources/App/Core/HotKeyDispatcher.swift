import Foundation
import AppKit
import SwiftUI

/// 热键触发后的动作分发器。HotKeyManager 触发后通过此类调用具体业务逻辑。
@MainActor
final class HotKeyDispatcher {
    static let shared = HotKeyDispatcher()

    /// 当前快速压缩任务的取消入口，供 HUD 的「取消」按钮中断
    private var cancelQuickWork: (() -> Void)?

    /// 通知授权每个进程只请求一次，且绝不阻塞热键响应（后台请求，失败不影响主流程）
    private static var didRequestNotificationAuth = false
    private func requestNotificationAuthInBackground() {
        guard !Self.didRequestNotificationAuth else { return }
        Self.didRequestNotificationAuth = true
        Task.detached(priority: .utility) {
            await AppNotification.requestAuthorization()
        }
    }

    func dispatch(actionId: HotKeyActionId) {
        AppLog.shared.log("收到 actionId=\(actionId.rawValue)（\(actionId.displayName)）", category: "Dispatcher", level: .hot)

        // 圆环菜单要「按下即出现」，不能等通知授权与 Finder 选中项的 AppleScript 往返。
        // 先显示圆环，选中项在后台线程异步补上（不阻塞淡入动画）。
        if actionId == .radialMenu {
            let modifiers = NSEvent.modifierFlags
            RadialMenuController.shared.show(modifiers: modifiers)
            let session = RadialMenuController.shared.currentSessionID
            Task {
                let urls = await FinderSelection.currentSelectionAsync()
                await MainActor.run {
                    RadialMenuController.shared.updateURLs(urls, session: session)
                    if RadialMenuController.shared.isShowing {
                        AppLog.shared.log("圆环预载选中项 \(urls.count) 个", category: "Dispatcher")
                    }
                }
            }
            return
        }

        requestNotificationAuthInBackground()

        Task { @MainActor in
            // 选中项在后台线程读取：AppleScript / AX 是同步 IPC，放主线程会卡住 HUD / 弹窗出现。
            // 不再固定 sleep 0.1s；只有读不到时才短等重试一次（覆盖热键触发瞬间的选区竞态）。
            var urls = await FinderSelection.currentSelectionAsync()
            AppLog.shared.log("首次读取选中项：\(urls.count) 个", category: "Dispatcher")

            if urls.isEmpty {
                try? await Task.sleep(nanoseconds: 120_000_000)
                urls = await FinderSelection.currentSelectionAsync()
                AppLog.shared.log("重试读取选中项：\(urls.count) 个", category: "Dispatcher")
            }

            switch actionId {
            case .compressQuick:
                guard !urls.isEmpty else {
                    AppLog.shared.log("compressQuick 无选中文件，发通知", category: "Dispatcher", level: .warn)
                    AppNotification.send(title: "未检测到选中文件", body: "请先在 Finder 中选中图片再按快捷键")
                    return
                }
                AppLog.shared.log("开始快速压缩 \(urls.count) 个文件", category: "Dispatcher")
                await runQuickCompress(urls: urls)
            case .compressInteractive:
                guard !urls.isEmpty else {
                    AppLog.shared.log("compressInteractive 无选中文件，发通知", category: "Dispatcher", level: .warn)
                    AppNotification.send(title: "未检测到选中文件", body: "请先在 Finder 中选中图片再按快捷键")
                    return
                }
                AppLog.shared.log("显示压缩弹窗 urls=\(urls.count)", category: "Dispatcher")
                showInteractivePopover(urls: urls, module: "compress")
            case .videoQuick:
                guard !urls.isEmpty else {
                    AppLog.shared.log("videoQuick 无选中文件，发通知", category: "Dispatcher", level: .warn)
                    AppNotification.send(title: "未检测到选中文件", body: "请先在 Finder 中选中视频再按快捷键")
                    return
                }
                AppLog.shared.log("开始快速视频压缩 \(urls.count) 个文件", category: "Dispatcher")
                await runQuickVideoCompress(urls: urls)
            case .radialMenu:
                // 已在方法开头处理（需要即时响应，不走 0.1s 延迟）
                break
            case .datefolderInteractive:
                AppLog.shared.log("显示新建文件夹弹窗 urls=\(urls.count)", category: "Dispatcher")
                showInteractivePopover(urls: urls, module: "datefolder")
            case .quickRename:
                guard !urls.isEmpty else {
                    AppNotification.send(title: "未检测到选中文件", body: "请先在 Finder 中选中文件再按快捷键")
                    return
                }
                if urls.count > 1 {
                    AppLog.shared.log("显示批量重命名弹窗 urls=\(urls.count)", category: "Dispatcher")
                    showInteractivePopover(urls: urls, module: "quickrenamebatch")
                } else {
                    AppLog.shared.log("显示快速改名弹窗 urls=\(urls.count)", category: "Dispatcher")
                    showInteractivePopover(urls: urls, module: "quickrename")
                }
            }
        }
    }

    /// 服务菜单转发来的快速压缩请求（urls 已知，不读 FinderSelection）
    func dispatchQuickWithUrls(urls: [URL]) {
        AppLog.shared.log("服务菜单转发快速压缩 urls=\(urls.count)", category: "Dispatcher", level: .hot)
        guard !urls.isEmpty else { return }
        Task { @MainActor in
            await runQuickCompress(urls: urls)
        }
    }

    /// 服务菜单转发来的视频压缩请求
    func dispatchVideoQuickWithUrls(urls: [URL]) {
        AppLog.shared.log("服务菜单转发视频压缩 urls=\(urls.count)", category: "Dispatcher", level: .hot)
        guard !urls.isEmpty else { return }
        Task { @MainActor in
            await runQuickVideoCompress(urls: urls)
        }
    }

    /// 服务菜单转发来的交互弹窗请求（urls 已知，不读 FinderSelection）
    func dispatchInteractiveWithUrls(urls: [URL], actionId: HotKeyActionId) {
        AppLog.shared.log("服务菜单转发交互弹窗 actionId=\(actionId.rawValue) urls=\(urls.count)", category: "Dispatcher", level: .hot)
        let module: String
        switch actionId {
        case .compressInteractive: module = "compress"
        case .datefolderInteractive: module = "datefolder"
        case .quickRename:
            module = urls.count > 1 ? "quickrenamebatch" : "quickrename"
        default: return
        }
        showInteractivePopover(urls: urls, module: module)
    }

    // MARK: - 快速压缩

    /// 快速压缩统一入口（快捷键 + 服务菜单都走这里）
    ///
    /// 与旧实现的关键差异：
    /// - 选中的非图片文件（视频/文档）在预检阶段就跳过，不再交给 sips 报错
    /// - 全程显示浮动进度面板，可取消
    /// - 失败文件逐个记录原因，结束后弹结果窗口并落盘报告
    func runQuickCompress(urls: [URL]) async {
        let defaults = UserDefaults.standard
        let qualityRaw = defaults.string(forKey: "quickQuality") ?? QualityLevel.high.rawValue
        let quality = QualityLevel(rawValue: qualityRaw) ?? .high
        let keepOriginal = defaults.object(forKey: "quickKeepOriginal") as? Bool ?? true
        let fmtRaw = defaults.string(forKey: "quickFormat") ?? CompressionFormat.jpeg.rawValue
        let format = CompressionFormat(rawValue: fmtRaw) ?? .jpeg

        // 单遍分类：原先三个 filter 会对每个 URL 重复判定 2~3 次类型
        var imageURLs: [URL] = []
        var videoURLs: [URL] = []
        var otherURLs: [URL] = []
        imageURLs.reserveCapacity(urls.count)
        for url in urls {
            if ImageItem.isSupportedImage(url) {
                imageURLs.append(url)
            } else if VideoItem.isSupportedVideo(url) {
                videoURLs.append(url)
            } else {
                otherURLs.append(url)
            }
        }

        // 只选了视频：直接走视频压缩，别让用户以为功能坏了
        if imageURLs.isEmpty && !videoURLs.isEmpty {
            AppLog.shared.log("选中项全是视频，转交视频压缩 \(videoURLs.count) 个", category: "Dispatcher")
            await runQuickVideoCompress(urls: videoURLs)
            return
        }

        guard !imageURLs.isEmpty else {
            let body: String
            if !videoURLs.isEmpty {
                body = "选中项是视频，请使用「视频·压缩」"
            } else {
                body = "请先在 Finder 中选中图片再按快捷键"
            }
            AppLog.shared.log("compressQuick 没有可压缩的图片，发通知", category: "Dispatcher", level: .warn)
            AppNotification.send(title: "未检测到图片", body: body)
            return
        }

        let resolver = ToolResolver()
        AppLog.shared.log("快速压缩开始 图片=\(imageURLs.count) 视频=\(videoURLs.count) 其他=\(otherURLs.count) keepOriginal=\(keepOriginal)", category: "Dispatcher")
        AppLog.shared.log("ToolResolver toolsDir=\(resolver.toolsDir) libExists=\(resolver.libExists)", category: "Dispatcher")

        let engine = CompressionEngine()
        let items = imageURLs.map { ImageItem(url: $0) }
        let totalCount = urls.count

        // 调色板变色预检：只对目标格式为有损 PNG / GIF 的图片做（其余格式不走调色板量化，零开销）。
        // 检测到按当前设置压缩会出色块时弹窗让用户选格式；选「仍按原设置」或未命中则原样压缩。
        guard let overrides = await resolvePaletteRisk(
            items: items, format: format, quality: quality,
            keepOriginal: keepOriginal, resolver: resolver
        ) else {
            // 用户在格式选择弹窗（或预检阶段）取消：收起浮层，结束本轮
            await MainActor.run {
                QuickCompressHUDController.shared.dismiss(animated: true)
            }
            return
        }

        await MainActor.run {
            QuickCompressHUDController.shared.begin(
                title: "正在压缩图片",
                total: totalCount,
                onCancel: { [weak self] in self?.cancelQuickWork?() }
            )
        }

        let work = Task {
            await engine.compress(
                items: items,
                format: format,
                quality: quality,
                keepOriginal: keepOriginal,
                overrides: overrides,
                onProgress: { progress in
                    Task { @MainActor in
                        QuickCompressHUDController.shared.update(progress)
                    }
                }
            )
        }
        cancelQuickWork = { work.cancel() }
        let outcome = await work.value
        cancelQuickWork = nil

        // 非图片项并入「跳过」，让最终汇总与用户选中的文件数对得上
        var skipped = outcome.report.skipped
        if !videoURLs.isEmpty {
            skipped.append(CompressionFailure(
                fileName: videoURLs.count == 1 ? videoURLs[0].lastPathComponent : "\(videoURLs.count) 个视频",
                path: videoURLs.first?.path ?? "",
                reason: "视频请使用「视频·压缩」（快捷键 ⌥⇧V）",
                detail: ""
            ))
        }
        if !otherURLs.isEmpty {
            skipped.append(CompressionFailure(
                fileName: otherURLs.count == 1 ? otherURLs[0].lastPathComponent : "\(otherURLs.count) 个其他文件",
                path: otherURLs.first?.path ?? "",
                reason: "不是图片文件，已跳过",
                detail: ""
            ))
        }

        let report = CompressionReport(
            startedAt: outcome.report.startedAt,
            finishedAt: Date(),
            total: totalCount,
            succeeded: outcome.report.succeeded,
            failures: outcome.report.failures,
            skipped: skipped,
            cancelled: outcome.report.cancelled
        )

        AppLog.shared.log("快速压缩完成 \(report.summaryLine)", category: "Dispatcher",
                          level: report.failedCount > 0 ? .warn : .success)

        if report.hasIssues {
            report.writeToDisk()
        }

        await MainActor.run {
            // 成功 1.8s 收起；有失败或跳过时留 5s，够用户点「查看明细」
            QuickCompressHUDController.shared.finish(report: report)
        }

        AppNotification.send(
            title: report.failedCount > 0 ? "压缩完成，有文件失败" : "压缩完成",
            body: report.notificationBody
        )

        // 明细只由用户点面板上的「查看明细」触发（见 QuickCompressHUD），这里不自动弹窗。
        // 早先失败时是自动弹的，结果用户没点也会冒出结果窗口。
    }

    // MARK: - 调色板变色预检（快速压缩）

    /// 压缩前预检「按当前设置压成有损 PNG / GIF 会不会变色」。
    ///
    /// 检测方式见 `PaletteRiskDetector`：512px 缩略图上用同档参数预演，统计饱和区色差与色偏，
    /// 约 0.4 秒/张，不用等真压完 30 秒才发现变色。
    ///
    /// - Returns: 每个受影响文件的覆盖压缩参数；空字典表示全部按 App 设置压缩；
    ///            `nil` 表示用户取消（弹窗取消 / 预检阶段取消 HUD）。
    private func resolvePaletteRisk(
        items: [ImageItem],
        format: CompressionFormat,
        quality: QualityLevel,
        keepOriginal: Bool,
        resolver: ToolResolver
    ) async -> [UUID: CompressionOverride]? {
        // 只检查真正会走调色板量化、且不会被引擎直接跳过的文件
        var requests: [PaletteRiskCheckRequest] = []
        for item in items {
            if CompressionNaming.skipCompressedEnabled,
               CompressionNaming.imageTag(inFileName: item.fileName) != nil { continue }
            let target: CompressionFormat
            if keepOriginal {
                // HEIC / TIFF 等未知图片格式走 sips 重编码或直接跳过，不会进调色板量化
                guard let sourceFormat = item.estimatedFormat else { continue }
                target = sourceFormat
            } else {
                target = format
            }
            guard PaletteRiskDetector.needsCheck(target: target, quality: quality) else { continue }
            requests.append(PaletteRiskCheckRequest(itemID: item.id, url: item.url, target: target))
        }
        guard !requests.isEmpty else { return [:] }

        let checkStarted = Date()
        await MainActor.run {
            QuickCompressHUDController.shared.begin(
                title: "正在检查色彩",
                total: requests.count,
                onCancel: { [weak self] in self?.cancelQuickWork?() }
            )
        }

        let checkWork = Task {
            await PaletteRiskDetector.checkAll(
                requests: requests,
                quality: quality,
                toolResolver: resolver,
                onProgress: { completed, total, name in
                    Task { @MainActor in
                        QuickCompressHUDController.shared.update(CompressionProgress(
                            completed: completed, total: total, currentFileName: name))
                    }
                }
            )
        }
        cancelQuickWork = { checkWork.cancel() }
        let risks = await checkWork.value
        cancelQuickWork = nil
        if checkWork.isCancelled {
            AppLog.shared.log("调色板预检已取消", category: "Compress")
            return nil
        }

        let risky = risks.filter(\.isRisky)
        let elapsed = String(format: "%.2fs", Date().timeIntervalSince(checkStarted))
        AppLog.shared.log("调色板预检完成 \(risks.count) 张 / 命中 \(risky.count) 张（\(elapsed)）", category: "Compress")
        for risk in risky {
            AppLog.shared.log("调色板预检命中 \(risk.fileName)：\(risk.metricsText)", category: "Compress", level: .warn)
        }
        guard !risky.isEmpty else { return [:] }

        // 记住的选择（格式 + 质量）直接生效，不再弹窗；未记住质量时默认用快速压缩的质量档
        let defaults = UserDefaults.standard
        let choice: PaletteRiskChoice
        var chosenQuality = quality
        if let raw = defaults.string(forKey: PaletteRiskChoice.defaultsKey),
           let remembered = PaletteRiskChoice(rawValue: raw) {
            choice = remembered
            if let qRaw = defaults.string(forKey: PaletteRiskChoice.qualityDefaultsKey),
               let savedQuality = QualityLevel(rawValue: qRaw) {
                chosenQuality = savedQuality
            }
            AppLog.shared.log("调色板预检沿用已记住的选择：\(remembered.title) · \(chosenQuality.displayName)", category: "Compress")
        } else {
            let settingText = Self.quickSettingText(format: format, quality: quality, keepOriginal: keepOriginal)
            let summary = PaletteRiskSummary(
                files: risky, totalImageCount: items.count,
                settingText: settingText, defaultQuality: quality
            )
            await MainActor.run {
                QuickCompressHUDController.shared.waiting(title: "等待选择格式", detail: "检测到按当前设置压缩会出现色块")
            }
            cancelQuickWork = { PaletteRiskDialogController.shared.cancel() }
            let picked: (choice: PaletteRiskChoice?, quality: QualityLevel?, remember: Bool) = await withCheckedContinuation { continuation in
                PaletteRiskDialogController.shared.show(summary: summary) { pickedChoice, pickedQuality, remember in
                    continuation.resume(returning: (pickedChoice, pickedQuality, remember))
                }
            }
            cancelQuickWork = nil
            guard let pickedChoice = picked.choice else {
                AppLog.shared.log("调色板预检弹窗被取消，终止快速压缩", category: "Compress")
                return nil
            }
            choice = pickedChoice
            chosenQuality = picked.quality ?? quality
            if picked.remember {
                defaults.set(pickedChoice.rawValue, forKey: PaletteRiskChoice.defaultsKey)
                defaults.set(chosenQuality.rawValue, forKey: PaletteRiskChoice.qualityDefaultsKey)
                AppLog.shared.log("已记住调色板处理选择：\(pickedChoice.title) · \(chosenQuality.displayName)", category: "Compress")
            }
        }

        var overrides: [UUID: CompressionOverride] = [:]
        if let override = choice.override(quality: chosenQuality) {
            for risk in risky { overrides[risk.itemID] = override }
        }
        AppLog.shared.log("调色板处理选择=\(choice.title)（\(chosenQuality.displayName)）覆盖 \(overrides.count) 张（其余 \(max(0, items.count - risky.count)) 张按原设置）", category: "Compress")
        return overrides
    }

    /// 弹窗里展示的「当前设置」描述
    private static func quickSettingText(format: CompressionFormat, quality: QualityLevel, keepOriginal: Bool) -> String {
        let formatPart = keepOriginal ? "保持原格式" : format.displayName
        return "\(formatPart) · \(quality.displayName)"
    }

    /// 视频快速压缩（无窗口，带浮动进度）
    func runQuickVideoCompress(urls: [URL]) async {
        let defaults = UserDefaults.standard
        let quality = VideoQuality(rawValue: defaults.string(forKey: "videoQuality") ?? "") ?? .balanced
        let resolution = VideoResolution(rawValue: defaults.string(forKey: "videoResolution") ?? "") ?? .original
        let codec = VideoCodec(rawValue: defaults.string(forKey: "videoCodec") ?? "") ?? .h264

        let videoURLs = urls.filter { VideoItem.isSupportedVideo($0) }
        guard !videoURLs.isEmpty else {
            AppNotification.send(title: "未检测到视频", body: "请先在 Finder 中选中 mp4/mov 等视频文件")
            return
        }

        AppLog.shared.log("视频快速压缩开始 \(videoURLs.count) 个 quality=\(quality.rawValue) resolution=\(resolution.rawValue) codec=\(codec.rawValue)", category: "Dispatcher")

        let engine = VideoCompressionEngine()
        let items = videoURLs.map { VideoItem(url: $0) }

        await MainActor.run {
            QuickCompressHUDController.shared.begin(
                title: "正在压缩视频",
                total: items.count,
                onCancel: { [weak self] in self?.cancelQuickWork?() }
            )
        }

        let work = Task {
            await engine.compress(
                items: items,
                quality: quality,
                resolution: resolution,
                codec: codec,
                onProgress: { progress in
                    Task { @MainActor in
                        QuickCompressHUDController.shared.update(progress)
                    }
                }
            )
        }
        cancelQuickWork = { work.cancel() }
        let outcome = await work.value
        cancelQuickWork = nil

        let report = outcome.report
        AppLog.shared.log("视频快速压缩完成 \(report.summaryLine)", category: "Dispatcher",
                          level: report.failedCount > 0 ? .warn : .success)
        if report.hasIssues { report.writeToDisk() }

        await MainActor.run {
            // 成功 1.8s 收起；有失败或跳过时留 5s，够用户点「查看明细」
            QuickCompressHUDController.shared.finish(report: report)
        }

        AppNotification.send(
            title: report.failedCount > 0 ? "视频压缩完成，有文件失败" : "视频压缩完成",
            body: report.notificationBody
        )

        // 与图片链路一致：明细只在用户点「查看明细」时弹出，不自动打扰
    }

    // MARK: - 弹出交互弹窗

    private func showInteractivePopover(urls: [URL], module: String) {
        guard let appDelegate = AppDelegate.shared else {
            AppLog.shared.log("AppDelegate.shared 不存在", category: "Dispatcher", level: .error)
            return
        }
        let state = appDelegate.appState

        // 先关闭已存在的弹窗窗口，防止重复堆积
        // 注意：必须在设置 preloadedURLs 之前关闭，因为 close() 会触发 windowWillClose，
        // 里面会清空 preloadedURLs。如果先设置 urls 再 close，urls 会被清空
        // 只关可见的：复用池里隐藏的旧外壳（level 同样是 screenSaver）不能被当成弹窗关掉，
        // 否则会误触发它的关闭回调（恢复前台 / 恢复主窗口）
        let existingPopups = NSApp.windows.filter { $0.level == .screenSaver && $0.isVisible }
        if !existingPopups.isEmpty {
            AppLog.shared.log("发现 \(existingPopups.count) 个已存在的弹窗窗口，关闭", category: "Dispatcher")
            for window in existingPopups {
                window.orderOut(nil)
                window.close()
            }
        }

        // 关闭旧窗口后再设置 urls，避免被 windowWillClose 清空
        state.preloadedURLs = urls
        // 注意：不设置 state.module / state.moduleArgs
        // openStandaloneWindow 创建的独立窗口直接用弹窗视图作为 root，不经过 ContentView 路由
        // 设置 state.module 会让主窗口的 ContentView 也切换成弹窗视图（用户看到"主窗口也变成弹窗"）
        // module 参数只用于下面决定创建哪种弹窗窗口

        AppLog.shared.log("创建独立窗口 module=\(module) urls=\(urls.count)", category: "Dispatcher")
        if module == "compress" {
            openStandaloneWindow(
                view: InteractivePopover().environment(state),
                moduleKey: "compress",
                fixedSize: CGSize(width: 580, height: 470)
            )
        } else if module == "quickrename" {
            openStandaloneWindow(
                view: QuickRenamePopover().environment(state),
                moduleKey: "quickrename",
                fixedSize: nil
            )
        } else if module == "quickrenamebatch" {
            openStandaloneWindow(
                view: QuickRenameBatchPopover().environment(state),
                moduleKey: "quickrenamebatch",
                fixedSize: nil
            )
        } else {
            // DateFolderPopover 高度随是否有选中文件变化（430 / 380）
            openStandaloneWindow(
                view: DateFolderPopover().environment(state),
                moduleKey: "datefolder",
                fixedSize: CGSize(width: 480, height: urls.isEmpty ? 380 : 430)
            )
        }
    }

    /// 当前唯一允许存在的弹窗。连点快捷键 / 服务与快捷键同时触发时，
    /// 只靠「遍历 NSApp.windows 按 level 过滤」会漏掉刚创建还没上屏的那个，于是叠出两块。
    private static weak var currentPopup: NSWindow?

    /// 可复用的弹窗外壳：窗口 + 毛玻璃容器 + hosting controller 常驻，
    /// 每次唤起只换 rootView（外层包一个变化的 `.id` 以重置各弹窗的 @State）并重新定位。
    /// 原先每次唤起都新建 NSHostingController + PopupChrome + NSWindow 并同步算 fittingSize，
    /// 日志实测要 76~130ms，弹窗因此慢半拍。
    private final class PopupShell {
        let window: PopupWindow
        let hosting: NSHostingController<AnyView>

        init(window: PopupWindow, hosting: NSHostingController<AnyView>) {
            self.window = window
            self.hosting = hosting
        }
    }

    private static var popupShells: [String: PopupShell] = [:]
    private static var popupSession = 0

    /// 当前弹窗窗口。弹窗视图在 onAppear 里必须用这个精确定位自己所在的窗口——
    /// 不能用 `NSApp.windows.first(where: { $0.level == .screenSaver })`：
    /// 被 close() 的旧窗口仍留在 NSApp.windows 里（isReleasedWhenClosed = false），
    /// 那个 first 很可能拿到旧的，再 makeKeyAndOrderFront 就把它重新显示出来，
    /// 于是屏幕上出现两块一模一样的弹窗（日志里 0.6s 后 弹窗=2 就是这么来的）。
    static var popupWindow: NSWindow? { currentPopup }

    /// 弹窗窗口校准（固定尺寸）：按内容尺寸 + 四周阴影边距设窗口大小。
    /// 各弹窗 `onAppear` 统一走这里，避免同串窗口设置在多处复制。
    static func calibratePopupWindow(fixedSize size: CGSize) {
        DispatchQueue.main.async {
            guard let window = popupWindow else { return }
            window.setContentSize(NSSize(width: size.width + 2 * Motion.popupShadowInset,
                                         height: size.height + 2 * Motion.popupShadowInset))
            presentPopupWindow(window)
        }
    }

    /// 弹窗窗口校准（自适应高度）：只给宽和高度上下限，高度由 SwiftUI 内容撑开。
    static func calibratePopupWindow(width: CGFloat, minHeight: CGFloat, maxHeight: CGFloat) {
        DispatchQueue.main.async {
            guard let window = popupWindow else { return }
            window.contentMinSize = NSSize(width: width + 2 * Motion.popupShadowInset,
                                           height: minHeight + 2 * Motion.popupShadowInset)
            window.contentMaxSize = NSSize(width: width + 2 * Motion.popupShadowInset,
                                           height: maxHeight + 2 * Motion.popupShadowInset)
            presentPopupWindow(window)
        }
    }

    /// 尺寸设定完后的公共收尾：不可调整大小、贴 Finder 定位、置顶并激活。
    private static func presentPopupWindow(_ window: NSWindow) {
        window.styleMask.remove(.resizable)
        window.isMovableByWindowBackground = true
        FinderSelection.positionWindowNearFinder(window)
        window.level = .screenSaver
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 唤起弹窗前的前台 App（一般是 Finder）。弹窗关掉后把前台还给它，
    /// 否则本 App 仍是 active，焦点会落到主窗口上，看起来就是「关掉弹窗又冒出主界面」。
    private static var previousFrontmost: NSRunningApplication?

    /// 弹窗期间临时收起的主窗口（弹窗关闭后**不恢复显示**：只清空记录）。
    /// 弹窗要拿键盘焦点就必须 `NSApp.activate`，而激活会把 App 的所有窗口一起抬到前台，
    /// 用户正开着的主界面就会跟着跳到最前面——只能先把它收起来。
    /// 之前关弹窗时会把这些窗口 orderFront 回来，结果就是「关掉弹窗主界面闪一下/又冒出来」，
    /// 所以现在关闭后保持隐藏，直接把前台还给 Finder。
    private static var suspendedWindows: [NSWindow] = []

    private static func suspendMainWindows() {
        let targets = NSApp.windows.filter { $0.level == .normal && $0.isVisible }
        guard !targets.isEmpty else { return }
        suspendedWindows = targets
        for window in targets { window.orderOut(nil) }
        AppLog.shared.log("弹窗期间临时收起主窗口 \(targets.count) 个", category: "Dispatcher")
    }

    /// 弹窗呈现前调用：记录前台 App（一般是 Finder）并临时收起主窗口。
    /// 快速压缩的调色板变色弹窗与交互弹窗共用，保证关闭后都回到 Finder、不闪主窗口。
    static func preparePopupActivation() {
        // 记录前台 App（必须在 NSApp.activate 之前）。
        // 若此刻前台仍是自己（上一块弹窗刚关、归还前台还在路上），保留上一次记录的值，
        // 否则关掉新弹窗后焦点回不到 Finder。
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmost = front
        }
        suspendMainWindows()
    }

    /// 弹窗关闭后调用：把前台还给唤起前的 App；弹窗期间收起的主窗口保持隐藏（不 orderFront）。
    static func finishPopupActivation() {
        restoreFrontmost(previousFrontmost)
        if !suspendedWindows.isEmpty {
            AppLog.shared.log("弹窗关闭：主窗口保持隐藏 \(suspendedWindows.count) 个，前台还给 Finder", category: "Dispatcher")
            suspendedWindows = []
        }
    }

    private static func restoreFrontmost(_ app: NSRunningApplication?) {
        guard let app,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              !app.isTerminated else { return }
        app.activate(options: [])
    }

    private func openStandaloneWindow<V: View>(view: V, moduleKey: String, fixedSize: CGSize?) {
        // 先收掉上一块（不管是哪条路径创建的）
        if let previous = Self.currentPopup {
            if previous.isVisible {
                previous.orderOut(nil)
                previous.close()
            }
            Self.currentPopup = nil
        }

        // 不收起主窗口：用户可能正开着设置界面，弹窗只是叠在上面。
        // （之前为了消除「两个窗口」把它 orderOut 了，但真因是旧弹窗被 onAppear 复活，
        //   现在那个已经修掉，没必要再动用户的窗口，也不该切 activationPolicy 把 Dock 图标藏了。）

        // 记录前台 App 并临时收起主窗口（必须在 NSApp.activate 之前）
        Self.preparePopupActivation()

        // 系统窗口阴影对无边框窗口是按内容 alpha 生成的，半径固定，压在这块薄面板上显得很重。
        // 关掉窗口阴影，改由 SwiftUI 自绘一圈淡阴影；四周留出 24pt 透明边距给阴影落位。
        // 最外圈再补一道 0.5pt 描边：只有阴影时面板边缘会糊进背景，加一条 hairline 才有「边界」。
        let shadowInset = PopupChrome.inset
        let shape = RoundedRectangle(cornerRadius: PopupChrome.corner, style: .continuous)
        // 阴影和毛玻璃都交给 PopupChrome（AppKit）画在内容下面：
        // 透明 + screenSaver 层级的窗口里，SwiftUI 的 material 拿不到窗口背后的采样
        // （圆环菜单踩过同样的坑），所以毛玻璃必须用 NSVisualEffectView。
        let content = view
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.appleDivider, lineWidth: 0.5))
            .padding(shadowInset)

        Self.popupSession &+= 1
        let session = Self.popupSession

        let isReused = Self.popupShells[moduleKey] != nil
        let shell: PopupShell
        if let cached = Self.popupShells[moduleKey] {
            shell = cached
        } else {
            let hosting = NSHostingController(rootView: AnyView(EmptyView()))
            let window = PopupWindow(contentViewController: hosting)
            // 无边框：之前用 .titled 保留红色关闭按钮，但会带一条系统标题栏，观感很突兀。
            // 关闭由右上角关闭按钮 / Esc 负责（见 PopoverCloseButton、PopupWindow.cancelOperation）。
            window.styleMask = [.borderless, .fullSizeContentView]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.isMovableByWindowBackground = true
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            // 标记为弹窗窗口（windowWillClose 用此判断）
            window.identifier = NSUserInterfaceItemIdentifier("InteractivePopup")

            // 内容搬进容器，容器最底层放「阴影 + 毛玻璃」
            if let oldContent = window.contentView {
                let hostView = oldContent
                let container = NSView(frame: hostView.bounds)
                container.wantsLayer = true
                hostView.removeFromSuperview()
                hostView.frame = container.bounds
                hostView.autoresizingMask = [.width, .height]
                let chrome = PopupChrome(frame: container.bounds)
                chrome.autoresizingMask = [.width, .height]
                container.addSubview(chrome)
                container.addSubview(hostView)
                window.contentView = container
            }

            // 关闭回调只挂一次：摘掉 Esc 监听、把前台还给 Finder（主窗口保持隐藏，不再弹回来）
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                   object: window,
                                                   queue: .main) { [weak window] _ in
                guard let window else { return }
                if let monitor = window.escMonitor {
                    NSEvent.removeMonitor(monitor)
                    window.escMonitor = nil
                }
                MainActor.assumeIsolated {
                    Self.finishPopupActivation()
                }
            }

            shell = PopupShell(window: window, hosting: hosting)
            Self.popupShells[moduleKey] = shell
        }

        let window = shell.window
        let hosting = shell.hosting
        // 先登记当前弹窗再换 rootView：视图 onAppear 会通过 popupWindow 找窗口校准
        Self.currentPopup = window
        // 换新 rootView：.id(session) 让 SwiftUI 丢弃上一次的 @State（输入框内容、选中项等）
        hosting.rootView = AnyView(content.id(session))

        // 去掉标题栏后没有红色关闭按钮了，Esc 是唯一的取消方式。
        // 只靠 NSWindow.cancelOperation 不够稳（焦点在输入框或 SwiftUI 视图里会被吃掉），
        // 这里再挂一个本地按键监听，窗口关闭时摘掉。
        if let oldMonitor = window.escMonitor {
            NSEvent.removeMonitor(oldMonitor)
            window.escMonitor = nil
        }
        window.escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, event.keyCode == 53, window.isKeyWindow else { return event }
            window.close()
            return nil
        }

        // 尺寸：固定尺寸的弹窗直接按已知内容尺寸设窗口，省掉一次同步 SwiftUI 布局（fittingSize）；
        // 自适应高度的弹窗（快速改名 / 批量改名）仍需量一次内容尺寸
        let contentSize: NSSize
        if let fixedSize {
            contentSize = NSSize(width: fixedSize.width + 2 * shadowInset,
                                 height: fixedSize.height + 2 * shadowInset)
        } else {
            hosting.view.layoutSubtreeIfNeeded()
            contentSize = hosting.view.fittingSize
        }
        window.setContentSize(contentSize)
        AppLog.shared.log("独立窗口就绪 module=\(moduleKey) size=\(Int(contentSize.width))x\(Int(contentSize.height)) reused=\(isReused)", category: "Dispatcher")

        // 定位到 Finder 窗口附近
        FinderSelection.positionWindowNearFinder(window)

        // 关键：不切换 activationPolicy（切到 regular 会唤出 SwiftUI WindowGroup 主窗口）
        // accessory 模式下也能显示独立 NSWindow，靠 NSApp.activate + screenSaver level 置顶
        window.level = .screenSaver
        Motion.present(window)
        NSApp.activate(ignoringOtherApps: true)
        // 再次激活确保置顶（macOS 有时需要两次）
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        AppLog.shared.log("独立窗口已显示 level=screenSaver（未切 activationPolicy）", category: "Dispatcher", level: .success)

        // 诊断：把此刻所有窗口的标识/层级/尺寸/可见性打进日志。
        // 「唤起两个弹窗」只能靠这个定位——是残留的旧弹窗，还是主窗口被一起抬起来了。
        let snapshot = NSApp.windows.map { w -> String in
            let id = w.identifier?.rawValue ?? "main"
            let size = "\(Int(w.frame.width))x\(Int(w.frame.height))"
            return "\(id)|L\(w.level.rawValue)|\(size)|\(w.isVisible ? "V" : "H")|a\(String(format: "%.2f", w.alphaValue))"
        }
        AppLog.shared.log("窗口快照[\(snapshot.count)] \(snapshot.joined(separator: " , "))",
                          category: "Dispatcher")

        // 再补一拍：创建瞬间的快照可能漏掉「稍后才冒出来的第二个窗口」
        // （SwiftUI 场景恢复、旧窗口延迟 orderFront 都发生在下一个 runloop）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let visible = NSApp.windows.filter { $0.isVisible }
            let popups = visible.filter { $0.identifier?.rawValue == "InteractivePopup" }
            AppLog.shared.log("0.6s 后可见窗口=\(visible.count) 弹窗=\(popups.count) "
                              + visible.map { "\($0.identifier?.rawValue ?? "main")@L\($0.level.rawValue)" }
                                        .joined(separator: ","),
                              category: "Dispatcher")
        }
    }
}

/// 无边框弹窗窗口。
///
/// `.borderless` 的 NSWindow 默认 `canBecomeKey == false`，里面的输入框会完全收不到键盘，
/// 所以必须显式放开；同时接管 Esc 关闭——去掉标题栏后用户没有红色关闭按钮可点。
///
/// 关闭时默认播放与入场镜像的退场动画（淡出 + 下滑，见 `Motion.dismiss`），
/// 动画结束后才真正 `super.close()` 触发 willClose 回调。
final class PopupWindow: NSWindow {
    /// 弹窗当前的本地 Esc 监听，窗口关闭时摘掉
    var escMonitor: Any?
    /// 关闭时是否播放退场动画（默认开启；需要「立即消失」的路径先 orderOut 再 close 即可绕过）
    var animatesClose = true

    private var isAnimatingClose = false
    /// 退场动画途中窗口被重新唤起时递增，作废尚未执行的关闭
    private var closeGeneration = 0

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func close() {
        guard animatesClose, isVisible, !isAnimatingClose else {
            closeImmediately()
            return
        }
        isAnimatingClose = true
        closeGeneration += 1
        let generation = closeGeneration
        Motion.dismiss(self) { [weak self] in
            guard let self, self.closeGeneration == generation, self.isAnimatingClose else { return }
            self.isAnimatingClose = false
            self.closeImmediately()
            // 窗口壳会被复用：隐藏后把透明度复位，避免下次入场从 0 开始
            self.alphaValue = 1
        }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        // 退场动画还没走完又被重新唤起：作废那次关闭，恢复正常显示
        closeGeneration += 1
        isAnimatingClose = false
        super.makeKeyAndOrderFront(sender)
    }

    /// 真正关闭（不带动画）。单独包一层是因为 escaping closure 里不能直接写 `super.close()`
    private func closeImmediately() {
        super.close()
    }
}

extension HotKeyDispatcher {
    /// 创建一块与各功能弹窗外观一致的独立浮层窗口：
    /// 无标题栏、圆角毛玻璃、自绘阴影、Esc 关闭。
    ///
    /// 与 `openStandaloneWindow` 的区别在于**不带弹窗互斥与前台恢复逻辑**——
    /// 那个是「一次只允许一个功能弹窗」的入口守卫，而这里给的是压缩结果这类
    /// 由其他入口弹出的次级窗口：它不该顺手关掉调用它的压缩弹窗，也不该改前台 App。
    static func makePopupStyledWindow<V: View>(content: V, size: CGSize) -> NSWindow {
        let inset = PopupChrome.inset
        let shape = RoundedRectangle(cornerRadius: PopupChrome.corner, style: .continuous)
        let framed = content
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.appleDivider, lineWidth: 0.5))
            .padding(inset)

        let hosting = NSHostingController(rootView: framed)
        let window = PopupWindow(contentViewController: hosting)
        window.styleMask = [.borderless, .fullSizeContentView]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // 内容搬进容器，容器最底层放「阴影 + 毛玻璃」，与功能弹窗同一套外壳
        if let oldContent = window.contentView {
            let hostView = oldContent
            let container = NSView(frame: hostView.bounds)
            container.wantsLayer = true
            hostView.removeFromSuperview()
            hostView.frame = container.bounds
            hostView.autoresizingMask = [.width, .height]
            let chrome = PopupChrome(frame: container.bounds)
            chrome.autoresizingMask = [.width, .height]
            container.addSubview(chrome)
            container.addSubview(hostView)
            window.contentView = container
        }

        window.setContentSize(NSSize(width: size.width + 2 * inset,
                                     height: size.height + 2 * inset))
        return window
    }
}

/// 弹窗的外壳：一层自绘阴影 + 一层 NSVisualEffectView 毛玻璃，垫在 SwiftUI 内容下面。
///
/// 为什么不用 SwiftUI 的 `.ultraThinMaterial`：这个窗口是透明 + `.screenSaver` 层级，
/// material 拿不到窗口背后的采样，只会渲染成半透明灰（圆环菜单踩过同一个坑）。
final class PopupChrome: NSView {
    /// 窗口四周留出的透明边距，给阴影落位
    static let inset: CGFloat = 24
    static let corner: CGFloat = 12

    private let shadowHost = NSView()
    private let effect = NSVisualEffectView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        shadowHost.wantsLayer = true
        shadowHost.layer?.shadowColor = NSColor.black.cgColor
        shadowHost.layer?.shadowOpacity = 0.22
        shadowHost.layer?.shadowRadius = 16
        shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -6)
        addSubview(shadowHost)

        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Self.corner
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        addSubview(effect)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        guard rect.width > 0, rect.height > 0 else { return }
        shadowHost.frame = rect
        shadowHost.layer?.shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: rect.size),
            cornerWidth: Self.corner,
            cornerHeight: Self.corner,
            transform: nil
        )
        effect.frame = rect
    }
}
