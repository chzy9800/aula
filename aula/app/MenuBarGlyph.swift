import AppKit

/// 菜单栏图标：和 App 图标同一个造型——对话气泡里一段声波。
/// 用代码画成矢量模板图（isTemplate），深浅色菜单栏、高分屏都自动适配。
///  - idle：空心气泡（没在听）
///  - live：实心气泡、声波镂空（正在听）
///  - dimmed：空心、半透明（服务还没好）
enum MenuBarGlyph {
    enum Style { case idle, live, dimmed }

    static func image(_ style: Style) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // 半透明要整体套一层：直接用半透明色画，尾巴和边框重叠处会叠深
            context.setAlpha(style == .dimmed ? 0.45 : 1)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { context.endTransparencyLayer() }
            context.setFillColor(NSColor.black.cgColor)
            context.setStrokeColor(NSColor.black.cgColor)

            let bubble = CGRect(x: 1.5, y: 4.5, width: 15, height: 11)
            let outline = CGMutablePath()
            outline.addRoundedRect(in: bubble, cornerWidth: 4.2, cornerHeight: 4.2)
            // 尾巴：左下角，和 App 图标一致
            let tail = CGMutablePath()
            tail.move(to: CGPoint(x: 4.0, y: 5.2))
            tail.addCurve(to: CGPoint(x: 2.6, y: 1.6), control1: CGPoint(x: 3.9, y: 3.6), control2: CGPoint(x: 3.4, y: 2.4))
            tail.addCurve(to: CGPoint(x: 8.2, y: 4.8), control1: CGPoint(x: 5.0, y: 1.8), control2: CGPoint(x: 6.8, y: 3.0))
            tail.closeSubpath()

            // 声波：四根竖条，中间高两边低
            let heights: [CGFloat] = [3.2, 6.6, 4.6, 2.4]
            let barWidth: CGFloat = 1.5, gap: CGFloat = 1.35
            let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
            var x = bubble.midX - total / 2
            let bars = CGMutablePath()
            for height in heights {
                bars.addRoundedRect(in: CGRect(x: x, y: bubble.midY - height / 2, width: barWidth, height: height),
                                    cornerWidth: barWidth / 2, cornerHeight: barWidth / 2)
                x += barWidth + gap
            }

            if style == .live {
                context.addPath(outline)
                context.addPath(tail)
                context.fillPath()
                context.setBlendMode(.clear)
                context.addPath(bars)
                context.fillPath()
            } else {
                context.setLineWidth(1.4)
                context.setLineJoin(.round)
                // 气泡和尾巴连成一个轮廓：先画尾巴实心，再描气泡边，最后把气泡内部挖空
                context.addPath(tail)
                context.fillPath()
                context.addPath(outline)
                context.strokePath()
                context.setBlendMode(.clear)
                context.addPath(CGPath(roundedRect: bubble.insetBy(dx: 0.7, dy: 0.7),
                                       cornerWidth: 3.5, cornerHeight: 3.5, transform: nil))
                context.fillPath()
                context.setBlendMode(.normal)
                context.addPath(bars)
                context.fillPath()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "aula"
        return image
    }
}
