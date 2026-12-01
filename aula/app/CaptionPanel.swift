import AppKit
import Combine

/// 悬浮双语字幕窗：上课时浮在任何窗口上面，不用切回主界面就能看见老师说了什么。
///
/// 数据来自 `ClassStore`（Combine 订阅），外观来自 `CaptionStyle`，与主界面同一套设置。
/// 交互对齐 AirTranslate 的 Floating Captions：整面拖动、右下角手柄缩放、位置尺寸记忆、
/// 不抢焦点（`.nonactivatingPanel`）、跨 Space 跟随（`.canJoinAllSpaces`）。
final class CaptionPanel: NSObject, NSWindowDelegate {

    private let panel: NSPanel
    private let stack: NSStackView
    private var cancellables: Set<AnyCancellable> = []
    private weak var store: ClassStore?
    private let style: CaptionStyle
    private var statusDot: NSView!
    /// 复用的文字框：草稿每秒逐字刷新 30 次，之前每次都删光重建一遍 NSTextField
    private var fields: [NSTextField] = []
    private var hovering = false

    private static let defaultSize = NSSize(width: 468, height: 156)
    private static let minSize = NSSize(width: 320, height: 96)
    private static let frameKey = "aula.floating.frame"

    init(style: CaptionStyle) {
        self.style = style
        let saved = Self.loadFrame()
        let rect = saved ?? NSRect(origin: .zero, size: Self.defaultSize)

        panel = NSPanel(contentRect: rect,
                        styleMask: [.borderless, .nonactivatingPanel, .resizable],
                        backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // .fullScreenAuxiliary：Zoom / Teams / 浏览器全屏时字幕也能浮在上面（之前一全屏字幕就没了）
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.minSize

        let effect = HoverEffectView(frame: NSRect(origin: .zero, size: rect.size))
        effect.material = .hudWindow
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]

        stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)

        // borderless 窗口拖不了边角，右下角自己画一个缩放手柄
        let handle = ResizeHandle(frame: NSRect(x: rect.width - 18, y: 0, width: 18, height: 18))
        handle.autoresizingMask = [.minXMargin, .maxYMargin]
        effect.addSubview(handle)

        // 左上角状态点：录音中是青色，出错是橙色。比文字省地方，扫一眼就知道在不在录
        statusDot = NSView(frame: NSRect(x: 9, y: rect.height - 13, width: 5, height: 5))
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 2.5
        statusDot.autoresizingMask = [.maxXMargin, .minYMargin]
        effect.addSubview(statusDot)

        panel.contentView = effect
        super.init()
        panel.delegate = self
        // 没在听课时浮窗变淡、不抢眼；鼠标移上去恢复清晰，方便看或拖
        effect.onHover = { [weak self] inside in
            self?.hovering = inside
            self?.applyStyle(animated: true)
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: effect.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: effect.bottomAnchor, constant: -12),
        ])

        if saved == nil { reposition() }
        applyStyle()
        observeStyle()
    }

    // MARK: - 绑定

    func bind(to store: ClassStore) {
        self.store = store
        store.$lines
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.render() }
            .store(in: &cancellables)
        store.$displayDraft
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.render() }
            .store(in: &cancellables)
        store.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                self.applyStyle(animated: true)
                self.render()
                if phase == .listening || phase == .starting {
                    self.show()
                } else if phase == .failed {
                    self.render()          // 失败也留着，让人看见原因
                }
            }
            .store(in: &cancellables)
        render()
    }

    private func observeStyle() {
        // 任意外观项变化都重绘。objectWillChange 在写入前触发，下一轮 runloop 再读新值
        style.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.applyStyle()
                    self?.render()
                }
            }
            .store(in: &cancellables)
    }

    private func applyStyle(animated: Bool = false) {
        let base = CGFloat(max(0.25, min(1, style.floatingOpacity)))
        let active = store?.phase == .listening || store?.phase == .starting || store?.phase == .failed
        let target = (active || hovering) ? base : base * 0.45
        if animated && !Motion.reduced {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = target
            }
        } else {
            panel.alphaValue = target
        }
        refreshStatusDot()
    }

    /// 左上角状态点：听课时红点呼吸（和主界面一致），出错橙色，空闲灰色
    private func refreshStatusDot() {
        guard let layer = statusDot?.layer else { return }
        let listening = store?.phase == .listening
        let color: NSColor
        switch store?.phase {
        case .listening: color = .systemRed
        case .starting, .failed: color = .systemOrange
        default: color = NSColor.secondaryLabelColor.withAlphaComponent(0.5)
        }
        layer.backgroundColor = color.cgColor
        if listening && !Motion.reduced {
            if layer.animation(forKey: "pulse") == nil {
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.35
                pulse.duration = 0.8
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(pulse, forKey: "pulse")
            }
        } else {
            layer.removeAnimation(forKey: "pulse")
        }
    }

    // MARK: - 显隐

    var visible: Bool { panel.isVisible }

    func show() {
        render()
        guard !panel.isVisible else { return }
        applyStyle()
        let final = panel.alphaValue
        if Motion.reduced {
            panel.orderFrontRegardless()
            return
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            panel.animator().alphaValue = final
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        if Motion.reduced {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            self.applyStyle()      // 恢复正常透明度，下次显示从这里淡入
        })
    }

    func toggle() { visible ? hide() : show() }

    /// 菜单里的「重置窗口位置与尺寸」
    func resetFrame() {
        var frame = panel.frame
        frame.size = Self.defaultSize
        panel.setFrame(frame, display: true)
        reposition()
    }

    private func reposition() {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 24,
                                     y: visible.maxY - panel.frame.height - 24))
        saveFrame()
    }

    // MARK: - 位置记忆

    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidEndLiveResize(_ notification: Notification) { saveFrame() }

    private func saveFrame() {
        let frame = panel.frame
        UserDefaults.standard.set([frame.origin.x, frame.origin.y, frame.width, frame.height],
                                  forKey: Self.frameKey)
    }

    private static func loadFrame() -> NSRect? {
        guard let values = UserDefaults.standard.array(forKey: frameKey) as? [Double],
              values.count == 4, values[2] >= 320, values[3] >= 96 else { return nil }
        let rect = NSRect(x: values[0], y: values[1], width: values[2], height: values[3])
        // 屏幕可能变了（拔掉外接显示器）：落在屏幕外就退回默认位置
        guard let screen = NSScreen.main else { return rect }
        let allowed = screen.visibleFrame.insetBy(dx: -200, dy: -200)
        return allowed.intersects(rect) ? rect : nil
    }

    // MARK: - 渲染

    /// 一行要显示什么：文字 + 角色
    private struct Spec: Equatable {
        enum Role { case target, source, draftTarget, draftSource, hint }
        let text: String
        let role: Role
    }

    private func render() {
        guard let store else { return }
        var specs: [Spec] = []
        let keep = max(1, min(6, style.floatingKeepLines))
        let tail = Array(store.lines.suffix(keep))
        if tail.isEmpty && store.displayDraft == nil {
            let hint: String
            switch store.phase {
            case .failed where !store.lastError.isEmpty: hint = store.lastError
            case .listening, .starting: hint = "正在聆听…\n老师一开口，双语字幕就会出现在这里"
            default: hint = "aula 在菜单栏待命\n⌥⌘R 开始听课，双语字幕会浮在这里"
            }
            specs.append(Spec(text: hint, role: .hint))
        } else {
            // 最新在上：课堂上眼睛盯着这里，最新的那句应该在视线落点上
            if let draft = store.displayDraft {
                if !draft.target.isEmpty { specs.append(Spec(text: draft.target, role: .draftTarget)) }
                specs.append(Spec(text: draft.source, role: .draftSource))
            }
            for line in tail.reversed() {
                if !line.target.isEmpty { specs.append(Spec(text: line.target, role: .target)) }
                if !line.source.isEmpty { specs.append(Spec(text: line.source, role: .source)) }
            }
        }

        // 复用已有文字框，只改内容；数量变了才增删
        while fields.count < specs.count {
            let field = NSTextField(wrappingLabelWithString: "")
            field.maximumNumberOfLines = 3
            field.lineBreakMode = .byTruncatingTail
            fields.append(field)
            stack.addArrangedSubview(field)
        }
        while fields.count > specs.count {
            let field = fields.removeLast()
            stack.removeView(field)
        }
        for (field, spec) in zip(fields, specs) {
            configure(field, spec)
        }
    }

    private func configure(_ field: NSTextField, _ spec: Spec) {
        let isTarget = spec.role == .target || spec.role == .draftTarget
        let size = isTarget ? style.floatingTextSize
            : (spec.role == .hint ? style.floatingSourceSize + 1 : style.floatingSourceSize)
        let font = NSFont.systemFont(ofSize: size, weight: isTarget ? .semibold : .regular)
        if field.font != font { field.font = font }
        let hex = isTarget ? style.textHex : style.sourceHex
        var color = NSColor(hex: hex) ?? (isTarget ? .labelColor : .secondaryLabelColor)
        // 草稿（还在说的那句）压暗一点，定稿后变实
        if spec.role == .draftTarget || spec.role == .draftSource {
            color = color.withAlphaComponent(color.alphaComponent * 0.68)
        }
        if field.textColor != color { field.textColor = color }
        if field.alignment != style.alignment.ns { field.alignment = style.alignment.ns }
        if style.outline && isTarget {
            if field.shadow == nil {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
                shadow.shadowBlurRadius = 0
                shadow.shadowOffset = NSSize(width: 0.6, height: -0.6)
                field.shadow = shadow
            }
        } else if field.shadow != nil {
            field.shadow = nil
        }
        if field.stringValue != spec.text { field.stringValue = spec.text }
    }

    /// 导出自检用：把浮窗当前内容渲染成 PNG
    func snapshot(to path: String) -> Bool {
        render()
        guard let view = panel.contentView else { return false }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }
}

/// 右下角缩放手柄
private final class ResizeHandle: NSView {
    override func resetCursorRects() {
        if #available(macOS 15.0, *) {
            addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
        } else {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    /// 两道细斜线，告诉人"这里能拖"
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
        for inset in [5.0, 9.0] {
            let path = NSBezierPath()
            path.lineWidth = 1.2
            path.lineCapStyle = .round
            path.move(to: NSPoint(x: bounds.maxX - inset, y: 4))
            path.line(to: NSPoint(x: bounds.maxX - 4, y: inset))
            path.stroke()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        var frame = window.frame
        // y 轴与鼠标方向相反：往下拖是变矮，所以高度减、原点跟着降
        frame.size.width = max(320, frame.width + event.deltaX)
        frame.size.height = max(96, frame.height - event.deltaY)
        frame.origin.y -= event.deltaY
        window.setFrame(frame, display: true)
    }
}

/// 能感知鼠标进出的毛玻璃底：用来在空闲时"鼠标移上去就变清晰"
private final class HoverEffectView: NSVisualEffectView {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(next)
        area = next
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}
