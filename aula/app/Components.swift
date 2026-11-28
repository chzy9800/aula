import SwiftUI
import AppKit

// 主界面、菜单栏面板、转录库共用的小部件。
// 注意：本机只有 Command Line Tools，没有 SwiftUI 宏插件，不能用 @State / @StateObject。
// 需要随时间变化的效果一律用 TimelineView 或 ButtonStyle 的 isPressed 驱动。

// MARK: - 动效

enum Motion {
    /// 系统「减弱动态效果」打开时：去掉位移和循环动画，只保留必要的淡入淡出
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// 常规状态变化（选中、切换、按钮）：快、自然减速
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.86)
    /// 内容进场（新句子、浮层出现）
    static let arrive = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.32)
    /// 文字替换的交叉淡化
    static let swap = Animation.easeInOut(duration: 0.22)

    static func ifAllowed(_ animation: Animation) -> Animation? { reduced ? nil : animation }
}

// MARK: - 听课状态

extension ClassStore.Phase {
    func label(serviceReady: Bool) -> String {
        switch self {
        case .listening: return "正在聆听"
        case .starting: return "启动中"
        case .stopping: return "收尾中"
        case .failed: return "出错了"
        case .idle: return serviceReady ? "已停止" : "服务启动中"
        }
    }

    func color(serviceReady: Bool) -> Color {
        switch self {
        case .listening: return Color(nsColor: .systemRed)
        case .starting, .stopping, .failed: return Color(nsColor: .systemOrange)
        case .idle: return serviceReady ? Color.secondary : Color(nsColor: .systemOrange)
        }
    }
}

/// 状态点：听课时外圈一圈圈往外扩（像录音灯），其它状态静止。
struct StatusDot: View {
    var color: Color
    var live: Bool
    var size: CGFloat = 7

    var body: some View {
        if live && !Motion.reduced {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let progress = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
                ZStack {
                    Circle()
                        .fill(color.opacity(0.35 * (1 - progress)))
                        .frame(width: size, height: size)
                        .scaleEffect(1 + progress * 1.6)
                    Circle().fill(color).frame(width: size, height: size)
                }
                .frame(width: size * 2.6, height: size * 2.6)
            }
            .frame(width: size, height: size)
        } else {
            Circle().fill(color).frame(width: size, height: size)
        }
    }
}

/// 字幕末尾的输入光标：表示"这句还在写"。画出来的细条，不用 ▌ 字符。
struct LiveCaret: View {
    var height: CGFloat
    var color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let wave = Motion.reduced ? 1 : (0.55 + 0.45 * cos(t * .pi * 1.6))
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(color.opacity(0.75 * wave))
                .frame(width: 2, height: height)
        }
        .frame(width: 2, height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - 按钮

/// 主操作按钮：实心胶囊，按下轻微收缩，松开回弹。
struct PillButtonStyle: ButtonStyle {
    var fill: Color
    var foreground: Color = .white
    var horizontal: CGFloat = 16
    var vertical: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, fill: fill, foreground: foreground,
                       horizontal: horizontal, vertical: vertical)
    }

    private struct PillButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let fill: Color
        let foreground: Color
        let horizontal: CGFloat
        let vertical: CGFloat
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(.horizontal, horizontal)
                .padding(.vertical, vertical)
                .foregroundStyle(foreground)
                .background(
                    Capsule(style: .continuous)
                        .fill(fill.opacity(isEnabled ? 1 : 0.4))
                        .shadow(color: fill.opacity(isEnabled ? 0.28 : 0), radius: 6, y: 2)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(configuration.isPressed ? 0.12 : 0))
                )
                .scaleEffect(configuration.isPressed && !Motion.reduced ? 0.96 : 1)
                .animation(Motion.snappy, value: configuration.isPressed)
                .contentShape(Capsule())
        }
    }
}

/// 次要按钮：透明底，按下出现浅底色。
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.10 : 0))
            )
            .contentShape(Capsule())
            .animation(Motion.snappy, value: configuration.isPressed)
    }
}

// MARK: - 兼容老系统的修饰

extension View {
    /// 文字内容变化时交叉淡化（macOS 13 起）
    @ViewBuilder
    func crossfadeText<V: Equatable>(_ value: V) -> some View {
        self.contentTransition(.opacity)
            .animation(Motion.swap, value: value)
    }

    /// 数字变化时滚动（macOS 14 起），老系统直接换
    @ViewBuilder
    func numericTransition<V: Equatable>(_ value: V) -> some View {
        if #available(macOS 14.0, *) {
            self.contentTransition(.numericText())
                .animation(Motion.snappy, value: value)
        } else {
            self
        }
    }

    /// SF Symbol 切换（播放 ↔ 停止）时用系统的替换动效（macOS 14 起）
    @ViewBuilder
    func symbolSwap() -> some View {
        if #available(macOS 14.0, *) {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }
}

// MARK: - 复制

enum Clipboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

// MARK: - 时间格式

enum Stamp {
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func clock(_ date: Date) -> String { time.string(from: date) }
}
