import SwiftUI
import UniformTypeIdentifiers

struct FormatConversionView: View {
    @Environment(AppState.self) private var state
    @State private var items: [FormatItem] = []
    @State private var isDropTargeted = false
    @State private var isConverting = false
    @State private var statusMessage: String?
    @State private var statusHasFailure = false
    @State private var showFilePicker = false
    @State private var hoveredItemID: UUID?
    @State private var targetFormat: TargetFormat = .png {
        didSet { UserDefaults.standard.set(targetFormat.rawValue, forKey: "format_target") }
    }
    @State private var trimEdges: Bool = UserDefaults.standard.bool(forKey: "format_trim_edges") {
        didSet { UserDefaults.standard.set(trimEdges, forKey: "format_trim_edges") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader("格式转化")
                .padding(.top, 20)
                .padding(.horizontal, 20)

            ZStack {
                if items.isEmpty {
                    dropZone
                } else {
                    VStack(spacing: 0) {
                        itemGrid
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider()
                        bottomBar
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appleCanvas)
        .background(FormatDropTargetView(items: $items, isTargeted: $isDropTargeted, statusMessage: $statusMessage))
        .onAppear {
            if let raw = UserDefaults.standard.string(forKey: "format_target"),
               let fmt = TargetFormat(rawValue: raw) {
                targetFormat = fmt
            }
            consumePendingInjection()
        }
        .onChange(of: state.pendingInjection) { _, _ in
            consumePendingInjection()
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: [.image, .init(filenameExtension: "psd")!],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let newItems = urls.filter { ImageItem.isSupportedImage($0) }.map { FormatItem(url: $0) }
                if !newItems.isEmpty {
                    // 换新批次，清掉上一轮的状态提示
                    items = newItems
                    statusMessage = nil
                }
            }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "arrow.down.doc.fill")
                .font(.system(size: 36))
                .foregroundStyle(isDropTargeted ? Color.appleBlue : Color.appleSoft)

            VStack(spacing: 8) {
                Text("拖拽图片到这里")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(Color.appleInk)

                Text("或")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Color.appleSoft)

                Button("选择文件") { showFilePicker = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 40)
                    .background(Color.appleBlue)
                    .clipShape(RoundedRectangle(cornerRadius: 980))
                    .contentShape(Rectangle())
            }

            Text("支持 PSD, PNG, JPEG, TIFF, GIF, WebP 等")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Color.appleMuted)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .stroke(isDropTargeted ? Color.appleBlue : Color.appleDropBorder,
                        style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 0.5, dash: [8]))
                .padding(20)
        )
    }

    private var itemGrid: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 12)], spacing: 12) {
                ForEach(items) { item in
                    itemCard(item: item)
                }
                addButton
            }
            .padding(24)
        }
    }

    private var addButton: some View {
        Button {
            showFilePicker = true
        } label: {
            VStack(spacing: 6) {
                VStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .regular))
                    Text("添加")
                        .font(.system(size: 13, weight: .regular))
                }
                .foregroundStyle(Color.appleSoft)
                .frame(width: 116, height: 116)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(Color.appleBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
                .contentShape(Rectangle())

                // 占位行：与文件卡片的文件名/状态两行同字体同间距，保证网格行内顶部对齐
                Text(" ")
                    .font(.system(size: 12, weight: .regular))
                    .lineLimit(1)
                    .frame(width: 116)
                Text(" ")
                    .font(.system(size: 11, weight: .medium))
            }
        }
        .buttonStyle(.plain)
    }

    private func itemCard(item: FormatItem) -> some View {
        let isHovered = hoveredItemID == item.id

        return VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ThumbnailView(url: item.url, size: 116, cornerRadius: 12)

                if isHovered {
                    Button(action: { items.removeAll { $0.id == item.id } }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.black.opacity(0.44))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                }
            }

            Text(item.fileName)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.appleInk)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 116)

            Text(statusLabel(for: item, size: item.fileSize))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(statusColor(for: item))
        }
        .onHover { hovering in
            hoveredItemID = hovering ? item.id : nil
        }
    }

    private func statusLabel(for item: FormatItem, size: UInt64) -> String {
        switch item.status {
        case .pending:
            return formatFileSize(size)
        case .converting:
            return "转换中…"
        case .completed:
            return formatFileSize(size)
        case .failed:
            return "失败"
        }
    }

    private func statusColor(for item: FormatItem) -> Color {
        switch item.status {
        case .failed:
            return Color.red
        default:
            return Color.appleSoft
        }
    }

    /// 参数区：转为（含「裁剪空白」开关）+ 操作行。
    /// 原来主按钮挤在「转为」那一行，一行里三组控件，挤且和另两页不一致。
    private var bottomBar: some View {
        VStack(spacing: ParamLayout.rowGap) {
            ParamRow("转为") {
                ForEach(TargetFormat.allCases) { fmt in
                    PillButton(
                        label: fmt.displayName,
                        isSelected: targetFormat == fmt,
                        action: { targetFormat = fmt }
                    )
                }
            } trailing: {
                Toggle("裁剪空白", isOn: $trimEdges)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12, weight: .regular))
            }

            PrimaryActionBar(
                title: "转换 \(items.count) 个文件",
                isBusy: isConverting,
                isEnabled: !items.isEmpty,
                secondary: SecondaryAction(
                    title: "转换并压缩",
                    help: "先转换并裁剪，再按快速压缩设置压缩一档",
                    action: convertAndCompress
                ),
                action: convert
            ) {
                if let statusMessage {
                    Text(statusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(statusHasFailure ? Color.red : Color.appleSuccess)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(Color.appleSurface)
    }

    private func convert() {
        isConverting = true
        statusMessage = nil
        let currentItems = items

        Task {
            let engine = FormatConversionEngine()
            let converted = await engine.convert(items: currentItems, target: targetFormat, trimEdges: trimEdges)
            await MainActor.run {
                let successCount = converted.filter {
                    if case .completed = $0.status { return true }
                    return false
                }.count
                let failedCount = converted.count - successCount
                if failedCount == 0 {
                    statusMessage = "转换成功（\(successCount) 个文件）"
                    statusHasFailure = false
                } else if successCount > 0 {
                    statusMessage = "转换完成：成功 \(successCount) · 失败 \(failedCount)"
                    statusHasFailure = true
                } else {
                    statusMessage = "转换失败"
                    statusHasFailure = true
                }
                items = converted
                isConverting = false
            }
        }
    }

    /// 转换 → 裁剪空白 → 快速压缩：先按当前设置转换，再对产物按「快速压缩」
    /// 配置（与快速压缩、暂存箱共用同一组 UserDefaults）压一档。
    /// 压缩成功时删除中间转换文件；压缩失败或跳过的保留转换产物，至少交出一个可用文件。
    private func convertAndCompress() {
        isConverting = true
        statusMessage = nil
        let currentItems = items
        let target = targetFormat
        let trim = trimEdges

        Task {
            let formatEngine = FormatConversionEngine()
            var converted = await formatEngine.convert(items: currentItems, target: target, trimEdges: trim)

            let defaults = UserDefaults.standard
            let quality = QualityLevel(rawValue: defaults.string(forKey: "quickQuality") ?? "") ?? .high
            let keepOriginal = defaults.object(forKey: "quickKeepOriginal") as? Bool ?? true
            let quickFormat = CompressionFormat(rawValue: defaults.string(forKey: "quickFormat") ?? "") ?? .jpeg

            let convertedIndices = converted.indices.filter { index in
                if case .completed = converted[index].status { return true }
                return false
            }

            var compressionFailureCount = 0
            if !convertedIndices.isEmpty {
                let inputs = convertedIndices.compactMap { index -> ImageItem? in
                    guard case .completed(let outputURL) = converted[index].status else { return nil }
                    return ImageItem(url: outputURL)
                }
                let outcome = await CompressionEngine().compress(
                    items: inputs,
                    format: quickFormat,
                    quality: quality,
                    keepOriginal: keepOriginal
                )

                for (offset, index) in convertedIndices.enumerated() {
                    guard case .completed(let intermediateURL) = converted[index].status else { continue }
                    switch outcome.items[offset].status {
                    case .completed(let result):
                        try? FileManager.default.removeItem(at: intermediateURL)
                        converted[index].status = .completed(outputURL: result.outputURL)
                    case .failed(let reason):
                        compressionFailureCount += 1
                        converted[index].status = .completed(outputURL: intermediateURL)
                        AppLog.shared.log(
                            "转换并压缩：压缩失败 \(intermediateURL.lastPathComponent) — \(reason)",
                            category: "Format", level: .warn)
                    default:
                        converted[index].status = .completed(outputURL: intermediateURL)
                    }
                }
            }

            await MainActor.run {
                let successCount = converted.filter {
                    if case .completed = $0.status { return true }
                    return false
                }.count
                let failedCount = converted.count - successCount
                if failedCount > 0 {
                    statusMessage = successCount > 0
                        ? "转换并压缩完成：成功 \(successCount) · 失败 \(failedCount)"
                        : "转换失败"
                    statusHasFailure = true
                } else if compressionFailureCount > 0 {
                    statusMessage = "转换并压缩完成：\(successCount) 个已转换，\(compressionFailureCount) 个压缩失败"
                    statusHasFailure = true
                } else {
                    statusMessage = "转换并压缩成功（\(successCount) 个文件）"
                    statusHasFailure = false
                }
                items = converted
                isConverting = false
            }
        }
    }

    /// 圆环菜单等入口「打开格式转化」时带入的访达选中文件。
    /// 用一次性通道而不是 preloadedURLs：本页常驻不重建，onAppear 只会触发一次。
    private func consumePendingInjection() {
        guard let injection = state.pendingInjection, injection.item == .format else { return }
        state.pendingInjection = nil
        injectFiles(injection.urls.filter { ImageItem.isSupportedImage($0) })
    }

    /// 与拖入同一套规则：上批已转换完成视为开新批次（替换），否则追加并按路径去重。
    private func injectFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let newItems = urls.map { FormatItem(url: $0) }
        let hasCompleted = items.contains { item in
            if case .completed = item.status { return true }
            return false
        }
        if hasCompleted {
            items = newItems
            statusMessage = nil
        } else {
            let existing = Set(items.map { $0.url.path })
            for item in newItems where !existing.contains(item.url.path) {
                items.append(item)
            }
        }
    }

    private func formatFileSize(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

/// 接受文件拖入（含 PSD），写入 FormatItem 列表。
private struct FormatDropTargetView: NSViewRepresentable {
    @Binding var items: [FormatItem]
    @Binding var isTargeted: Bool
    @Binding var statusMessage: String?

    func makeNSView(context: Context) -> NSView {
        let view = FormatDropTargetNSView()
        view.items = $items
        view.isTargeted = $isTargeted
        view.statusMessage = $statusMessage
        view.registerForDraggedTypes([.fileURL])
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject {}
}

private class FormatDropTargetNSView: NSView {
    var items: Binding<[FormatItem]>?
    var isTargeted: Binding<Bool>?
    var statusMessage: Binding<String?>?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isTargeted?.wrappedValue = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isTargeted?.wrappedValue = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isTargeted?.wrappedValue = false
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              !urls.isEmpty else { return false }
        let newItems = urls.filter { ImageItem.isSupportedImage($0) }.map { FormatItem(url: $0) }
        guard !newItems.isEmpty else { return true }

        let hasCompleted = (items?.wrappedValue ?? []).contains { item in
            if case .completed = item.status { return true }
            return false
        }
        if hasCompleted {
            // 上一批已转换成功：拖入视为开启新批次，清空旧文件与状态提示
            items?.wrappedValue = newItems
            statusMessage?.wrappedValue = nil
        } else {
            // 未转换时追加并按路径去重（与压缩窗口行为一致）
            let existing = Set(items?.wrappedValue.map { $0.url.path } ?? [])
            for item in newItems where !existing.contains(item.url.path) {
                items?.wrappedValue.append(item)
            }
        }
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        isTargeted?.wrappedValue = false
    }
}