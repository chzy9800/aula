// 生成 aula 的 App 图标（铺满的方形，系统负责切圆角）：深蓝底 + 白色对话气泡，气泡里左边是声波、右边是两行字幕（声音 → 字幕）。
// 用法：swiftc -O scripts/icon/make_icon.swift -o /tmp/make_icon && /tmp/make_icon aula/app/Resources
// 输出 aula.icns（和预览用的 aula-1024.png）。改配色、比例都在这个文件里。
import AppKit

func hex(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: a)
}

struct Palette { let top: UInt32; let bottom: UInt32; let barTop: UInt32; let barBottom: UInt32; let ink: UInt32; let glow: UInt32 }

func render(_ p: Palette, size: Int, to url: URL) {
    let s = CGFloat(size) / 1024
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    let space = CGColorSpace(name: CGColorSpace.displayP3)!

    // 底板铺满整张、不透明、不画圆角：macOS 26 起系统自己切成标准圆角（还会加玻璃边）。
    // 实测：按老规矩自己画好圆角、四周留透明边的图标，会被系统塞进一个灰色圆角框里，很难看。
    let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let bg = CGGradient(colorsSpace: space, colors: [hex(p.top), hex(p.bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 1024), end: CGPoint(x: 512, y: 0), options: [])
    // 左上柔光
    let glow = CGGradient(colorsSpace: space, colors: [hex(p.glow, 0.55), hex(p.glow, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 360, y: 980), startRadius: 0,
                           endCenter: CGPoint(x: 360, y: 980), endRadius: 760, options: [])
    _ = full

    // 前景放大一点：系统切圆角时整张会缩进图标网格，按 824 宽设计的比例要放大回来
    ctx.translateBy(x: 512, y: 512)
    ctx.scaleBy(x: 1.16, y: 1.16)
    ctx.translateBy(x: -512, y: -512)

    // 气泡
    let bubble = CGRect(x: 222, y: 330, width: 580, height: 410)
    let bubblePath = CGMutablePath()
    bubblePath.addRoundedRect(in: bubble, cornerWidth: 150, cornerHeight: 150)
    // 尾巴：左下角
    let tail = CGMutablePath()
    tail.move(to: CGPoint(x: 330, y: 360))
    tail.addCurve(to: CGPoint(x: 262, y: 262), control1: CGPoint(x: 322, y: 318), control2: CGPoint(x: 300, y: 284))
    tail.addCurve(to: CGPoint(x: 440, y: 338), control1: CGPoint(x: 340, y: 262), control2: CGPoint(x: 400, y: 296))
    tail.closeSubpath()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: hex(0x000000, 0.22))
    ctx.addPath(bubblePath); ctx.addPath(tail); ctx.setFillColor(hex(0xffffff)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(bubblePath); ctx.addPath(tail); ctx.clip()
    let paper = CGGradient(colorsSpace: space, colors: [hex(0xffffff), hex(0xEEF0F6)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(paper, start: CGPoint(x: 512, y: 740), end: CGPoint(x: 512, y: 262), options: [])
    ctx.restoreGState()

    // 声波：竖条，渐变色
    let centerY = bubble.midY
    let barWidth: CGFloat = 40, gap: CGFloat = 26
    let heights: [CGFloat] = [96, 196, 140, 70]
    // 声波 + 字幕整组在气泡里水平居中
    let lineGap: CGFloat = 22, lineLong: CGFloat = 172, lineShort: CGFloat = 118
    let groupWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap + lineGap + lineLong
    var x: CGFloat = bubble.midX - groupWidth / 2
    let bars = CGMutablePath()
    for h in heights {
        bars.addRoundedRect(in: CGRect(x: x, y: centerY - h / 2, width: barWidth, height: h), cornerWidth: barWidth / 2, cornerHeight: barWidth / 2)
        x += barWidth + gap
    }
    ctx.saveGState()
    ctx.addPath(bars); ctx.clip()
    let barGradient = CGGradient(colorsSpace: space, colors: [hex(p.barTop), hex(p.barBottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(barGradient, start: CGPoint(x: 0, y: centerY + 100), end: CGPoint(x: 0, y: centerY - 100), options: [])
    ctx.restoreGState()

    // 字幕：两行横条（上面原文浅、下面译文深）
    let lineX = x - gap + lineGap, lineH: CGFloat = 40
    ctx.addPath(CGPath(roundedRect: CGRect(x: lineX, y: centerY + 14, width: lineLong, height: lineH), cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    ctx.setFillColor(hex(p.ink, 0.32)); ctx.fillPath()
    ctx.addPath(CGPath(roundedRect: CGRect(x: lineX, y: centerY - 14 - lineH, width: lineShort, height: lineH), cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    ctx.setFillColor(hex(p.ink)); ctx.fillPath()

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let palette = Palette(top: 0x2E3A7A, bottom: 0x131833, barTop: 0xFF8A5C, barBottom: 0xEC3B5E, ink: 0x1F2440, glow: 0x6C7FFF)
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("aula.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    render(palette, size: base, to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    render(palette, size: base * 2, to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
render(palette, size: 1024, to: out.appendingPathComponent("aula-1024.png"))
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", out.appendingPathComponent("aula.icns").path]
try! task.run(); task.waitUntilExit()
print(task.terminationStatus == 0 ? "写好了 \(out.path)/aula.icns" : "iconutil 失败")
