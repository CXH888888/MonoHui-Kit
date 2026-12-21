import Foundation
import ImageIO
import CoreGraphics

/// 调色板变色预检的请求条目
struct PaletteRiskCheckRequest: Sendable {
    let itemID: UUID
    let url: URL
    let target: CompressionFormat
}

/// 一张图按当前设置（有损 PNG / GIF）压缩后「会不会变色」的预检结果。
struct ColorShiftRisk: Sendable {
    let itemID: UUID
    let fileName: String
    let url: URL
    let target: CompressionFormat
    /// 缩略图上 pngquant / gifsicle 实际输出的颜色数
    let paletteColors: Int
    /// 饱和像素（max-min>40）占比
    let saturatedShare: Double
    /// 饱和像素平均绝对色差（0…255）
    let saturatedMAE: Double
    /// 饱和像素三通道平均有符号色偏（0…255）
    let saturatedBias: Double
    let isRisky: Bool

    var metricsText: String {
        String(format: "色数 %d · 饱和占比 %.1f%% · 饱和色差 %.1f · 色偏 %.2f",
               paletteColors, saturatedShare * 100, saturatedMAE, saturatedBias)
    }

    /// 弹窗文件列表里展示的精简指标
    var shortMetricsText: String {
        String(format: "%d 色 · 色差 %.1f · 色偏 %.2f", paletteColors, saturatedMAE, saturatedBias)
    }
}

/// 有损 PNG / GIF 的「调色板变色」预检。
///
/// 背景：PNG 有损档用 pngquant 做调色板量化，`--quality=min-max` 的 max 是「达到即可」的
/// 上限，pngquant 会主动减色去逼近它；而它的质量分来自**全图平均 MSE**。大面积纯色背景
/// （雪地、白底）会把彩色主体的误差平均掉，导致一张 6500 万像素的照片被压到 25 色，
/// 草莓渐变出现色块/偏色，pngquant 自报 Q 却仍是 85。
///
/// 做法：把源图缩到 512px，用与正式压缩**同一档参数**压一遍略图（实测缩略图与全尺寸的
/// 调色板色数几乎一致：24 vs 25、256 vs 256、50 vs 46），再比较两张略图在**饱和像素**上的
/// 色差与色偏。全程约 0.3~0.5 秒，可以在真正开压之前判断，避免压完 30 秒再问用户。
///
/// 阈值（2026-12-21 实测样本标定）：
/// - 饱和像素占比 < 0.5% 时样本太少，不做判定（近灰阶图）
/// - 饱和区平均色差 > 4.0/255 或 平均色偏 > 1.0/255 → 判为有变色风险
///   实测：食欲1 q75 = 9.19 / 1.58（报）、食欲1 q100 = 4.35 / 0.13（报）、
///   截图 q75 强调色被偏 = 17.62 / 15.19（报）；图标 3.63 / 0.74、logo 3.25 / 0.43、
///   食欲2 q75 1.66 / 0.10（不报）。
enum PaletteRiskDetector {

    // MARK: - 阈值

    static let thumbnailMaxPixel = 512
    /// 饱和像素判定：max(r,g,b) - min(r,g,b) > 40
    static let saturationThreshold = 40
    /// 饱和像素占比低于该值时不做判定（样本太少，指标没有统计意义）
    static let minSaturatedShare = 0.005
    /// 饱和区平均绝对色差阈值（0…255）
    static let saturatedMAEThreshold = 4.0
    /// 饱和区平均有符号色偏阈值（0…255）
    static let saturatedBiasThreshold = 1.0

    // MARK: - 入口

    /// 只有调色板格式（有损 PNG / GIF）才会把颜色压到 256 色以内；其余格式零开销跳过。
    static func needsCheck(target: CompressionFormat, quality: QualityLevel) -> Bool {
        switch target {
        case .png: return quality != .lossless
        case .gif: return true
        default: return false
        }
    }

    /// 并发预检一批文件（并发上限默认 4，与压缩一致）。
    static func checkAll(
        requests: [PaletteRiskCheckRequest],
        quality: QualityLevel,
        toolResolver: ToolResolver,
        concurrency: Int = 4,
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async -> [ColorShiftRisk] {
        let total = requests.count
        guard total > 0 else { return [] }

        var results: [ColorShiftRisk] = []
        var completed = 0
        await withTaskGroup(of: ColorShiftRisk?.self) { group in
            var next = 0
            let seed = min(max(1, concurrency), total)
            for _ in 0..<seed {
                let request = requests[next]
                next += 1
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    return await check(request: request, quality: quality, toolResolver: toolResolver)
                }
            }
            for await risk in group {
                completed += 1
                if let risk { results.append(risk) }
                onProgress?(completed, total, risk?.fileName ?? "")
                if Task.isCancelled { continue }
                if next < total {
                    let request = requests[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        return await check(request: request, quality: quality, toolResolver: toolResolver)
                    }
                }
            }
        }
        return results.sorted { $0.fileName < $1.fileName }
    }

    /// 单文件预检。无法解码 / 工具异常时返回 nil（按「无风险」处理，不拦正常压缩）。
    static func check(
        request: PaletteRiskCheckRequest,
        quality: QualityLevel,
        toolResolver: ToolResolver
    ) async -> ColorShiftRisk? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MonoHuiKitPaletteRisk", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) 源图缩略图（≤512px），写成 PNG 作为预演输入
        let thumbURL = dir.appendingPathComponent("thumb.png")
        guard let thumb = makeThumbnail(url: request.url, maxPixel: thumbnailMaxPixel),
              writePNG(thumb, to: thumbURL) else { return nil }

        // 2) 用正式压缩同款参数压略图
        let outURL = dir.appendingPathComponent("out.\(request.target == .gif ? "gif" : "png")")
        guard await reduceThumbnail(
            input: thumbURL, output: outURL, target: request.target,
            quality: quality, dir: dir, toolResolver: toolResolver
        ) else { return nil }

        // 3) 两张略图逐像素比较
        guard let src = rgbaPixels(of: thumbURL), let dst = rgbaPixels(of: outURL),
              src.width == dst.width, src.height == dst.height else { return nil }

        let pixelCount = src.width * src.height
        guard pixelCount > 0 else { return nil }

        var satCount = 0
        var errorSum = 0.0
        var sumDR = 0.0, sumDG = 0.0, sumDB = 0.0
        var dstColors = Set<UInt32>()
        dstColors.reserveCapacity(512)

        for i in 0..<pixelCount {
            let o = i * 4
            let r = Int(src.pixels[o]), g = Int(src.pixels[o + 1]), b = Int(src.pixels[o + 2])
            let r2 = Int(dst.pixels[o]), g2 = Int(dst.pixels[o + 1]), b2 = Int(dst.pixels[o + 2])
            dstColors.insert(UInt32(r2) << 16 | UInt32(g2) << 8 | UInt32(b2))

            let maxC = max(r, g, b), minC = min(r, g, b)
            guard maxC - minC > saturationThreshold else { continue }
            satCount += 1
            errorSum += Double(abs(r - r2) + abs(g - g2) + abs(b - b2)) / 3.0
            sumDR += Double(r2 - r)
            sumDG += Double(g2 - g)
            sumDB += Double(b2 - b)
        }

        let share = Double(satCount) / Double(pixelCount)
        let mae = satCount > 0 ? errorSum / Double(satCount) : 0
        let bias = satCount > 0 ? (abs(sumDR) + abs(sumDG) + abs(sumDB)) / (3.0 * Double(satCount)) : 0
        let risky = share >= minSaturatedShare
            && (mae > saturatedMAEThreshold || bias > saturatedBiasThreshold)

        let paletteColors = request.target == .png
            ? (pngPaletteCount(url: outURL) ?? dstColors.count)
            : dstColors.count

        return ColorShiftRisk(
            itemID: request.itemID,
            fileName: request.url.lastPathComponent,
            url: request.url,
            target: request.target,
            paletteColors: paletteColors,
            saturatedShare: share,
            saturatedMAE: mae,
            saturatedBias: bias,
            isRisky: risky
        )
    }

    // MARK: - 缩略图预演

    /// 用与正式压缩相同的工具与参数压略图。
    /// pngquant 退出码 99（该档达不到质量下限）时正式流程会改用 256 色重试，不会坍缩，直接按无风险处理。
    private static func reduceThumbnail(
        input: URL,
        output: URL,
        target: CompressionFormat,
        quality: QualityLevel,
        dir: URL,
        toolResolver: ToolResolver
    ) async -> Bool {
        switch target {
        case .png:
            guard toolResolver.toolExists("pngquant") else { return false }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "\(toolResolver.toolsDir)/pngquant")
            proc.arguments = [
                "--force", "--quality=\(pngQualityArg(quality))",
                "--output", output.path, "--", input.path
            ]
            guard let status = await runTool(proc, toolResolver: toolResolver) else { return false }
            return status == 0 && FileManager.default.fileExists(atPath: output.path)

        case .gif:
            // gifsicle 只吃 GIF：先用 sips 把略图转成 GIF，再用 gifsicle 按档位减色（与正式链路一致）
            guard toolResolver.toolExists("gifsicle") else { return false }
            let gifInput = dir.appendingPathComponent("thumb-src.gif")
            let sips = Process()
            sips.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
            sips.arguments = ["-s", "format", "gif", input.path, "--out", gifInput.path]
            guard let sipsStatus = await runTool(sips, toolResolver: toolResolver),
                  sipsStatus == 0, FileManager.default.fileExists(atPath: gifInput.path) else { return false }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "\(toolResolver.toolsDir)/gifsicle")
            proc.arguments = [
                "-O3", "--colors", "\(gifColorCount(quality))",
                "-o", output.path, gifInput.path
            ]
            guard let status = await runTool(proc, toolResolver: toolResolver) else { return false }
            return status == 0 && FileManager.default.fileExists(atPath: output.path)

        default:
            return false
        }
    }

    /// 执行工具进程（带 15 秒看门狗与 DYLD_LIBRARY_PATH 注入）。返回退出码，超时/启动失败返回 nil。
    private static func runTool(
        _ proc: Process,
        toolResolver: ToolResolver,
        timeout: TimeInterval = 15
    ) async -> Int32? {
        if toolResolver.libExists {
            var env = ProcessInfo.processInfo.environment
            env["DYLD_LIBRARY_PATH"] = toolResolver.libDir
            proc.environment = env
        }
        let state = PaletteToolTimeoutState()
        let watchdog = DispatchWorkItem {
            state.markTimedOut()
            if proc.isRunning { proc.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }

        guard let result = try? await ProcessRunner.run(proc) else { return nil }
        if state.timedOut { return nil }
        return result.status
    }

    // MARK: - 图像读写

    /// 用 ImageIO 生成缩略图（≤ maxPixel，自动按 EXIF 方向摆正）
    static func makeThumbnail(url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }

    private struct RGBAImage {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    /// 把图片画到不透明白底上并读成 RGBA8（透明区域合成到白色，便于统一比较）
    private static func rgbaPixels(of url: URL) -> RGBAImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width * height <= 4096 * 4096 else { return nil }

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: info
            ) else { return false }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? RGBAImage(width: width, height: height, pixels: pixels) : nil
    }

    /// 读取 PNG 的 PLTE 条目数（调色板色数）；不是调色板 PNG 返回 nil
    static func pngPaletteCount(url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url), data.count > 8 else { return nil }
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard Array(data.prefix(8)) == signature else { return nil }

        var offset = 8
        while offset + 8 <= data.count {
            let length = Int(data[offset]) << 24 | Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if type == "PLTE" { return length / 3 }
            if type == "IDAT" { return nil }
            offset += 12 + length
        }
        return nil
    }
}

private final class PaletteToolTimeoutState: @unchecked Sendable {
    private let lock = NSLock()
    private var _timedOut = false

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _timedOut
    }

    func markTimedOut() {
        lock.lock()
        _timedOut = true
        lock.unlock()
    }
}
