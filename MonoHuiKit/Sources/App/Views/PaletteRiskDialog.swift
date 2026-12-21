import SwiftUI
import AppKit

/// 调色板变色弹窗里用户可选的处置方式。
/// 原始值会写入 UserDefaults（paletteRiskChoice）用于「记住选择」。
enum PaletteRiskChoice: String, CaseIterable, Identifiable {
    case jpeg
    case webp
    case avif
    case pngLossless
    case keep

    var id: String { rawValue }

    /// 记住选择使用的 UserDefaults 键
    static let defaultsKey = "paletteRiskChoice"
    /// 记住的质量档位（与 defaultsKey 配套；未记住时默认用快速压缩的质量档）
    static let qualityDefaultsKey = "paletteRiskQuality"

    var title: String {
        switch self {
        case .jpeg: return "JPEG"
        case .webp: return "WebP"
        case .avif: return "AVIF"
        case .pngLossless: return "PNG 无损"
        case .keep: return "仍按原设置压缩"
        }
    }

    var detail: String {
        switch self {
        case .jpeg: return "兼容性最好，照片不会出现色块"
        case .webp: return "体积更小，macOS 与主流浏览器支持"
        case .avif: return "体积最小，较新的图片格式"
        case .pngLossless: return "固定无损，完全不变色，但体积大、耗时更长"
        case .keep: return "保留有损 PNG，渐变处仍会出现色块"
        }
    }

    var isRecommended: Bool { self == .jpeg }

    /// 弹窗里直接展示的四个格式选项（「仍按原设置压缩」放在底部次要操作）
    static let formatOptions: [PaletteRiskChoice] = [.jpeg, .webp, .avif, .pngLossless]

    /// 选完后受影响文件的压缩参数；nil 表示保持 App 原设置。
    /// PNG 无损档固定走无损（oxipng），不受弹窗里选择的质量档影响。
    func override(quality: QualityLevel) -> CompressionOverride? {
        switch self {
        case .jpeg: return CompressionOverride(format: .jpeg, quality: quality)
        case .webp: return CompressionOverride(format: .webp, quality: quality)
        case .avif: return CompressionOverride(format: .avif, quality: quality)
        case .pngLossless: return CompressionOverride(format: .png, quality: .lossless)
        case .keep: return nil
        }
    }
}

/// 弹窗展示所需的上下文
struct PaletteRiskSummary {
    /// 预检命中的文件（已按文件名排序）
    let files: [ColorShiftRisk]
    /// 本次快速压缩的图片总数
    let totalImageCount: Int
    /// 当前设置的一句话描述，如「保持原格式 · 高（90）」或「PNG · 高（90）」
    let settingText: String
    /// 弹窗里质量档位的默认选中值（快速压缩设置的质量档）
    let defaultQuality: QualityLevel
}

/// 按当前设置压缩会变色时的格式与质量选择弹窗。
///
/// 视觉与「压缩结果」「压缩参数」弹窗一致：无标题栏、圆角毛玻璃、右上角关闭 + Esc。
/// 质量默认沿用快速压缩设置，可在弹窗里改选；格式行点击即按所选质量生效
/// （快速压缩不想要二次确认）；底部保留「仍按原设置压缩」与「取消」。
struct PaletteRiskDialogView: View {
    let summary: PaletteRiskSummary
    var onChoose: (PaletteRiskChoice, QualityLevel, Bool) -> Void
    var onCancel: () -> Void

    @State private var quality: QualityLevel
    @State private var remember = false
    @State private var hovered: PaletteRiskChoice?

    init(
        summary: PaletteRiskSummary,
        onChoose: @escaping (PaletteRiskChoice, QualityLevel, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.summary = summary
        self.onChoose = onChoose
        self.onCancel = onCancel
        _quality = State(initialValue: summary.defaultQuality)
    }

    /// 弹窗宽度（高度由 `panelHeight(for:)` 按内容计算）
    static let panelWidth: CGFloat = 520

    /// 按命中文件数计算弹窗高度（内容自适应，避免固定高度在只有 1 个文件时底部留一大块空白）。
    /// 基准值按「标题 + 2 行说明 + 1 个文件行 + 质量选择 + 4 个格式选项 + 开关 + 底部按钮 + 20pt 余量」量得；
    /// 文件行在卡片内只加自身高度，脚注是外层 VStack 子项需额外算 12pt 间距。
    static func panelHeight(for summary: PaletteRiskSummary) -> CGFloat {
        let rows = min(max(summary.files.count, 1), 3)
        let moreRow: CGFloat = summary.files.count > 3 ? 29 : 0
        let footnote: CGFloat = summary.totalImageCount > summary.files.count ? 26 : 0
        return 532 + CGFloat(rows - 1) * 31 + moreRow + footnote
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider().padding(.horizontal, -24)
            message
            fileCard
            qualityPicker
            options
            if summary.totalImageCount > summary.files.count {
                Text("只影响检测到的 \(summary.files.count) 张图片，其余 \(summary.totalImageCount - summary.files.count) 张仍按原设置压缩。")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.appleMuted)
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(24)
        .frame(width: Self.panelWidth, height: Self.panelHeight(for: summary))
        .background(Color.applePopupCanvas)
    }

    // MARK: - 标题

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(Color.orange)
            Text("按当前设置压缩会出现色块")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(Color.appleInk)
            Spacer(minLength: 8)
            PopoverCloseButton()
        }
    }

    // MARK: - 说明

    private var message: some View {
        Text("检测到 \(summary.files.count) 张图片按当前设置（\(summary.settingText)）压缩时，颜色会被压到 256 色以内，照片的渐变区域会出现色块或偏色。建议改用下面的格式与质量：")
            .font(.system(size: 13))
            .foregroundStyle(Color.appleSoft)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var fileCard: some View {
        let shown = Array(summary.files.prefix(3))
        let remaining = summary.files.count - shown.count
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.itemID) { index, risk in
                HStack(spacing: 8) {
                    Text(risk.fileName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.appleInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(risk.shortMetricsText)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.appleMuted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                if index < shown.count - 1 || remaining > 0 {
                    Divider().padding(.leading, 12)
                }
            }
            if remaining > 0 {
                Text("等 \(summary.files.count) 张（其余 \(remaining) 张同类）")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.appleSoft)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
            }
        }
        .background(Color.appleSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.appleDivider, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 质量选择（默认沿用快速压缩设置）

    private var qualityPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("压缩质量")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.appleSoft)
                if quality.id == summary.defaultQuality.id {
                    Text("· 默认沿用快速压缩设置")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.appleMuted)
                }
            }
            HStack(spacing: 6) {
                ForEach(QualityLevel.allCases) { level in
                    PillButton(
                        label: level.displayName,
                        isSelected: quality.id == level.id,
                        action: { quality = level }
                    )
                }
            }
        }
    }

    // MARK: - 格式选项

    private var options: some View {
        VStack(spacing: 6) {
            ForEach(PaletteRiskChoice.formatOptions) { choice in
                optionRow(choice)
            }
        }
    }

    private func optionRow(_ choice: PaletteRiskChoice) -> some View {
        Button {
            onChoose(choice, quality, remember)
        } label: {
            HStack(spacing: 8) {
                Text(choice.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.appleInk)
                if choice.isRecommended {
                    Text("推荐")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.appleBlue)
                        .clipShape(Capsule())
                }
                Spacer(minLength: 8)
                Text(choice.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.appleSoft)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.appleMuted)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(hovered == choice ? Color.appleSurface2 : Color.appleSurface)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(hovered == choice ? Color.appleBlue.opacity(0.65) : Color.appleDivider, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hovered = choice
            } else if hovered == choice {
                hovered = nil
            }
        }
    }

    // MARK: - 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("记住这次的选择（格式与质量），下次不再询问", isOn: $remember)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .foregroundStyle(Color.appleSoft)

            HStack(spacing: 10) {
                Button {
                    onChoose(.keep, quality, remember)
                } label: {
                    Text("仍按原设置压缩")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.appleSoft)
                        .underline()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("保持当前有损 PNG 设置继续压缩，渐变处仍会有色块")

                Spacer(minLength: 8)

                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Color.appleInk)
                        .padding(.horizontal, 18)
                        .frame(height: 32)
                        .background(Color.appleSurface2)
                        .clipShape(RoundedRectangle(cornerRadius: 980))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - 窗口控制

@MainActor
final class PaletteRiskDialogController {
    static let shared = PaletteRiskDialogController()

    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var completion: ((PaletteRiskChoice?, QualityLevel?, Bool) -> Void)?
    /// 用户在弹窗里选好的结果；等窗口退场动画结束（willClose）后再回调
    private var pendingResult: (choice: PaletteRiskChoice?, quality: QualityLevel?, remember: Bool)?

    private init() {}

    var isShowing: Bool { window?.isVisible ?? false }

    /// 显示弹窗并异步等待选择；completion 的 choice 为 nil 表示取消（点取消 / Esc / × / HUD 取消）
    func show(
        summary: PaletteRiskSummary,
        completion: @escaping (PaletteRiskChoice?, QualityLevel?, Bool) -> Void
    ) {
        // 先收掉上一块，避免连点叠窗口
        closeSilently()
        self.completion = completion
        self.pendingResult = nil

        let size = CGSize(width: PaletteRiskDialogView.panelWidth, height: PaletteRiskDialogView.panelHeight(for: summary))
        let view = PaletteRiskDialogView(
            summary: summary,
            onChoose: { [weak self] choice, quality, remember in
                self?.requestClose(choice: choice, quality: quality, remember: remember)
            },
            onCancel: { [weak self] in
                self?.requestClose(choice: nil, quality: nil, remember: false)
            }
        )
        let window = HotKeyDispatcher.makePopupStyledWindow(content: view, size: size)
        window.level = .screenSaver
        // 与其他功能弹窗一致：以访达窗口为基准居中（无访达窗口时跟随光标所在屏），不按整块屏幕居中
        FinderSelection.positionWindowNearFinder(window)

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleWindowClosed()
            }
        }

        // 弹窗要拿键盘焦点必须激活 App：先记录前台 App（Finder）并临时收起主窗口，
        // 关闭时再还原前台——否则激活会把主窗口一起抬上来，关闭弹窗后主界面会留在屏幕上/闪一下
        HotKeyDispatcher.preparePopupActivation()
        self.window = window
        Motion.present(window)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// HUD 的取消按钮 / 流程取消：等价于在弹窗里点「取消」
    func cancel() {
        requestClose(choice: nil, quality: nil, remember: false)
    }

    /// 记录用户选择并请求关窗；PopupWindow 会播放退场动画（淡出 + 下滑），
    /// 动画结束后真正 close → willClose → `handleWindowClosed` 才回调流程。
    private func requestClose(choice: PaletteRiskChoice?, quality: QualityLevel?, remember: Bool) {
        guard completion != nil else { return }
        pendingResult = (choice, quality, remember)
        if let win = window, win.isVisible {
            win.close()
        } else {
            handleWindowClosed()
        }
    }

    /// 窗口已真正关闭（退场动画结束，或用户点 × / Esc）：还原前台并回调结果
    private func handleWindowClosed() {
        guard let callback = completion else { return }
        let result = pendingResult
        completion = nil
        pendingResult = nil
        removeObserver()
        window = nil
        HotKeyDispatcher.finishPopupActivation()
        callback(result?.choice, result?.quality, result?.remember ?? false)
    }

    private func closeSilently() {
        let hadWindow = window != nil
        removeObserver()
        window?.orderOut(nil)
        window?.close()
        window = nil
        completion = nil
        pendingResult = nil
        if hadWindow {
            HotKeyDispatcher.finishPopupActivation()
        }
    }

    private func removeObserver() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
    }
}
