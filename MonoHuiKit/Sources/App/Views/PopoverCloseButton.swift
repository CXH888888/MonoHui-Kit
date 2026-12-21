import SwiftUI
import AppKit

/// 弹窗右上角的关闭按钮。
///
/// 弹窗改成无边框后没有系统红灯了，靠这个 + Esc 取消。
/// 视觉圆形 26×26，命中 / hover 判定 38×38（比图标大一圈，不用瞄准）。
///
/// hover 底色用「深色模式白 18% / 浅色模式黑 9%」的动态色：原先用的 `appleSurface3`
/// 在深色模式下是比弹窗底还暗的灰（0.15），hover 圆几乎看不见，所以看起来「又小又淡」。
struct PopoverCloseButton: View {
    @State private var hovering = false

    private let hitSize: CGFloat = 38
    private let circleSize: CGFloat = 26

    private var hoverFill: Color {
        Color.dynamic(light: Color.black.opacity(0.09),
                      dark: Color.white.opacity(0.18))
    }

    var body: some View {
        Button {
            closeHostWindow()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? Color.appleInk : Color.appleSoft)
                .frame(width: circleSize, height: circleSize)
                .background(
                    Circle().fill(hovering ? hoverFill : Color.clear)
                )
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.easeFast, value: hovering)
        .keyboardShortcut(.cancelAction)
        .help("关闭（Esc）")
    }

    private func closeHostWindow() {
        let host = NSApp.keyWindow ?? NSApp.windows.first { $0.level == .screenSaver }
        host?.close()
    }
}
