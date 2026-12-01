import SwiftUI
import AppKit

/// 上课界面。布局与交互对照 AirTranslate 的主窗口重做过：
///
///   ┌──────────────────────────────────────────────┐
///   │ ● 已停止    ⌘ 西班牙语 to 中文        ⌘ 转写  │  ← 工具条
///   ├──────────────────────────────────────────────┤
///   │              ▮▮▮▮▮▮▮▮▮▮                     │
///   │            已准备好开始聆听                   │  ← 空态
///   │          西班牙语 to 中文 · whisper           │
///   │              (▶ 开始聆听)                     │
///   │                                              │
///   │  ┌────────────────────────────────────────┐  │
///   │  │ ▶开始 │ Mac音频 麦克风 │ ⋯更多控制  00:12│  │  ← 悬浮控制条
///   │  └────────────────────────────────────────┘  │
///   └──────────────────────────────────────────────┘
///
/// 三处关键差异（相对旧版）：底部控制条改成**浮在内容上**的胶囊、空态居中且有
/// 音频可视化、主操作统一成青色胶囊按钮。工具条取代了原来的大标题 header——
/// 上课时视线在字幕上，标题占地方。
struct ClassView: View {

    @ObservedObject var store: ClassStore
    /// 必须单独观察：嵌套在 store 里的 ObservableObject 变更不会自动传播到视图
    @ObservedObject var style: CaptionStyle
    @ObservedObject var settings: AppSettings
    @ObservedObject var providerStore: ProviderStore

    /// 菜单动作由外层注入：ClassView 不该知道窗口怎么开
    var onOpenSettings: () -> Void = {}
    var onToggleCaptions: () -> Void = {}
    var onDiagnose: () -> Void = {}
    /// 打开转录库里这节课的复习界面（回放、分析）
    var onOpenReview: (String?) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                transcript
                controlBar
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
                if let warning = store.translationWarning {
                    VStack {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.regularMaterial))
                            .padding(.horizontal, 22)
                            .padding(.top, 10)
                        Spacer()
                    }
                    .transition(.opacity)
                }
                if store.justFinished, store.phase == .idle, !store.lines.isEmpty, store.markToast == nil {
                    finishedBanner
                        .padding(.bottom, 74)
                        .transition(Motion.reduced ? .opacity : .opacity.combined(with: .offset(y: 8)))
                }
                if let toast = store.markToast {
                    Text(toast)
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule(style: .continuous).fill(.regularMaterial)
                            .shadow(color: .black.opacity(0.10), radius: 8, y: 3))
                        .padding(.bottom, 74)
                        .transition(Motion.reduced ? .opacity : .opacity.combined(with: .offset(y: 8)))
                        .allowsHitTesting(false)
                }
            }
            .background { markShortcuts }
            if store.showNotesPanel {
                Divider().opacity(0.5)
                NotesPanel(store: store)
                    .frame(width: 290)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(Motion.ifAllowed(Motion.snappy), value: store.showNotesPanel)
        .frame(minWidth: 760, minHeight: 540)
        .background(background)
        .background { translationHook }
        .sheet(isPresented: $store.showDigestSheet) {
            DigestSheet(store: store)
        }
    }

    /// macOS 15–25 的 Apple 翻译会话只能从可见窗口里的 .translationTask 拿到。
    /// macOS 26+ 直接建会话，这个钩子不会被触发。
    @ViewBuilder
    private var translationHook: some View {
        if #available(macOS 15.0, *) {
            TranslationHook(translator: AppleTranslator.shared)
        }
    }

    /// 键盘标记：⌘1 重点 / ⌘2 没懂 / ⌘3 考点（悬停哪句标哪句，否则标最新一句），⌘J 开关笔记栏。
    /// 按钮藏在背景里——快捷键必须挂在视图树里的按钮上才生效。
    private var markShortcuts: some View {
        ZStack {
            ForEach(MarkKind.flags) { kind in
                Button("") { store.toggleMark(kind) }
                    .keyboardShortcut(KeyEquivalent(kind.shortcut ?? " "), modifiers: .command)
            }
            Button("") { store.showNotesPanel.toggle() }
                .keyboardShortcut("j", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 下课后的提示：这节课多少句、标了几处，一键去复习和 AI 分析（之前这个入口藏在「更多」里）
    private var finishedBanner: some View {
        let flagged = store.marks.filter { $0.kind != .note }.count
        return HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.teal)
            Text("这节课 \(store.lines.count) 句" + (flagged > 0 ? " · 标记 \(flagged) 处" : ""))
                .font(.system(size: 12, weight: .medium))
            Button {
                store.justFinished = false
                onOpenReview(store.currentSessionId)
            } label: {
                Text("课后复习与 AI 分析").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(PillButtonStyle(fill: Theme.teal, horizontal: 12, vertical: 5))
            Button {
                store.justFinished = false
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关掉提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 7)
        .background(Capsule(style: .continuous).fill(.regularMaterial)
            .shadow(color: .black.opacity(0.10), radius: 10, y: 3))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    /// 听课中音源不能换：控制条上那一格换成三个标记按钮
    private var markButtons: some View {
        HStack(spacing: 2) {
            ForEach(MarkKind.flags) { kind in
                Button {
                    store.toggleMark(kind)
                } label: {
                    Label(kind.label, systemImage: kind.icon)
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(kind.color)
                        .frame(width: 34, height: 26)
                        .contentShape(Capsule())
                }
                .buttonStyle(QuietButtonStyle())
                .help("把最新一句标为「\(kind.label)」（⌘\(kind.shortcut.map(String.init) ?? "")，在别的应用里 ⌃⌥\(kind.shortcut.map(String.init) ?? "")）")
            }
        }
        .padding(3)
        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
        .transition(.opacity)
    }

    // MARK: - 悬浮控制条

    private var controlBar: some View {
        HStack(spacing: 10) {
            Button {
                if store.canStop { store.stop() } else if store.canStart { store.start() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.canStop ? "stop.fill" : "play.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .symbolSwap()
                    Text(store.canStop ? "停止" : "开始")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .frame(minWidth: 52)
            }
            .buttonStyle(PillButtonStyle(fill: store.canStop ? Color(nsColor: .systemRed) : Theme.teal))
            .animation(Motion.snappy, value: store.canStop)
            .disabled(!store.canStart && !store.canStop)
            .keyboardShortcut("r", modifiers: [.command, .option])
            .help(store.canStop ? "停止听课（⌥⌘R）" : "开始听课（⌥⌘R）")

            Group {
                if store.phase == .listening || store.phase == .starting {
                    markButtons
                } else {
                    sourceSegment
                }
            }
            .animation(Motion.swap, value: store.phase == .listening)

            Menu {
                Button("课后复习与 AI 分析…") { onOpenReview(store.currentSessionId) }
                    .disabled(store.currentSessionId == nil)
                Button(store.showNotesPanel ? "收起笔记栏" : "显示笔记栏") { store.showNotesPanel.toggle() }
                Button("字幕浮窗") { onToggleCaptions() }
                Button("音频诊断…") { onDiagnose() }
                Divider()
                Button("设置…") { onOpenSettings() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "ellipsis").font(.system(size: 11))
                    Text("更多").font(.system(size: 12))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer(minLength: 6)

            if !store.showNotesPanel {
                Text("\(store.lines.count) 句")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .numericTransition(store.lines.count)
                    .padding(.trailing, 8)
            }
        }
        .padding(7)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.10), radius: 14, y: 5)
        )
        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }

    /// 音源分段：选中底块在两项之间滑动，而不是闪现
    private static let segmentWidth: CGFloat = 74

    private var sourceSegment: some View {
        let kinds: [ClassStore.SourceKind] = [.systemAudio, .microphone]
        let index = CGFloat(kinds.firstIndex(of: store.sourceKind) ?? 0)
        return ZStack(alignment: .leading) {
            Capsule(style: .continuous)
                .fill(Theme.segmentSelected)
                .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                .frame(width: Self.segmentWidth, height: 26)
                .offset(x: index * Self.segmentWidth)
                .animation(Motion.ifAllowed(Motion.snappy), value: store.sourceKind)
            HStack(spacing: 0) {
                ForEach(kinds) { kind in
                    Button {
                        if store.phase == .idle || store.phase == .failed { store.sourceKind = kind }
                    } label: {
                        Text(kind.shortLabel)
                            .font(.system(size: 12, weight: store.sourceKind == kind ? .semibold : .regular))
                            .foregroundStyle(store.sourceKind == kind ? Color.primary : Color.secondary)
                            .frame(width: Self.segmentWidth, height: 26)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .fixedSize()
        .padding(3)
        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
        .opacity(store.phase == .idle || store.phase == .failed ? 1 : 0.55)
        .disabled(!(store.phase == .idle || store.phase == .failed))
        .help(store.phase == .idle ? store.sourceKind.hint : "听课中不能切换声音来源")
    }

    // MARK: - 逐句列表

    /// 列表底部锚点：放在草稿行之后，高度就是给悬浮控制条留的空白。
    private static let bottomAnchor = "transcript-bottom"

    /// 任何会让底部内容变高的变化：新句、最后一句译文到达/被替换、草稿多出一行
    private var bottomSignature: Int {
        var hasher = Hasher()
        hasher.combine(store.lines.count)
        hasher.combine(store.lines.last?.target)
        // 草稿每秒逐字刷新 30 次，不能每次都触发滚动（会抖）：按"大约多了一行"分桶
        hasher.combine(store.displayDraft == nil)
        hasher.combine((store.displayDraft?.source.count ?? 0) / 40)
        hasher.combine((store.displayDraft?.target.count ?? 0) / 18)
        return hasher.finalize()
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if store.lines.isEmpty && store.displayDraft == nil {
                        emptyState
                            .transition(.opacity)
                    }
                    ForEach(store.lines) { line in
                        row(line)
                            .id(line.id)
                            .transition(Motion.reduced
                                        ? .opacity
                                        : .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)),
                                                      removal: .opacity))
                    }
                    if let draft = store.displayDraft {
                        draftRow(draft)
                            .id(-1)
                            .transition(.opacity)
                    }
                    Color.clear
                        .frame(height: 84)     // 给悬浮控制条留出空间
                        .id(Self.bottomAnchor)
                }
                .animation(Motion.arrive, value: store.lines.count)
                .animation(Motion.swap, value: store.displayDraft == nil)
                .padding(.horizontal, 26)
                .padding(.top, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(FollowTracker(following: $store.followLatest))
            .onChange(of: store.scrollTarget) { target in
                guard let target else { return }
                store.followLatest = false
                withAnimation(Motion.ifAllowed(.easeInOut(duration: 0.3))) {
                    proxy.scrollTo(target, anchor: .center)
                }
                store.scrollTarget = nil
            }
            .onChange(of: bottomSignature) { _ in
                // 用户往上翻着看旧句子时不抢滚动条；跟随模式下才自动到底
                if store.followLatest { scrollToBottom(proxy) }
            }
            .overlay(alignment: .bottom) {
                Group {
                    if !store.followLatest && !store.lines.isEmpty {
                        Button {
                            store.followLatest = true
                            scrollToBottom(proxy)
                        } label: {
                            Label("回到最新", systemImage: "arrow.down")
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule(style: .continuous).fill(.regularMaterial)
                                    .shadow(color: .black.opacity(0.10), radius: 8, y: 3))
                                .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.downArrow, modifiers: .command)
                        .help("回到最新一句（⌘↓）")
                        .padding(.bottom, 74)
                        .transition(Motion.reduced ? .opacity
                                    : .opacity.combined(with: .offset(y: 12)))
                    }
                }
                .animation(Motion.arrive, value: store.followLatest)
            }
            .mask(alignment: .center) {
                if style.fadeMask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: 18)
                        Rectangle().fill(.black)
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 22)
                    }
                } else {
                    Rectangle().fill(.black)
                }
            }
        }
    }

    /// 空译文有两种含义：还在流式（显示省略号）/ 模型弃权（显示"未译"）。
    /// 后者必须可见——让人知道"这句没翻"而不是以为界面卡了。
    private func displayTarget(_ line: ClassStore.Line) -> String {
        if !line.target.isEmpty { return line.target }
        return line.streaming ? "…" : "（这句没译出来）"
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(Motion.ifAllowed(.easeOut(duration: 0.2))) {
            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
        }
    }

    private func row(_ line: ClassStore.Line) -> some View {
        let flags = store.kinds(for: line.id)
        let notes = store.marks.filter { $0.kind == .note && $0.seq == line.id }
        return VStack(alignment: style.alignment.horizontal, spacing: 4) {
            HStack(spacing: 7) {
                // 有时间轴就显示课堂时间（和录音、笔记对得上），老数据退回墙上时间
                Text(line.endMs > 0 ? Timecode.label(line.startMs) : Stamp.clock(line.at))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .help(Stamp.clock(line.at))
                ForEach(MarkKind.flags.filter { flags.contains($0) }) { kind in
                    MarkBadge(kind: kind)
                }
                if line.refined {
                    Circle()
                        .fill(Color(nsColor: .systemGreen).opacity(0.7))
                        .frame(width: 4, height: 4)
                        .help("这句已由大模型精译")
                        .transition(.opacity)
                }
                if !line.speaker.isEmpty {
                    Text(line.speaker)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.teal)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(Theme.teal.opacity(0.16)))
                        .help("说话人（声学特征聚类，仅供参考）")
                }
            }
            if settings.outputMode != .translationOnly, !line.source.isEmpty {
                Text(line.source)
                    .font(.system(size: style.sourceFontSize))
                    .foregroundStyle(style.sourceColor)
                    .multilineTextAlignment(style.alignment.swiftUI)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if settings.outputMode != .sourceOnly {
                HStack(alignment: .lastTextBaseline, spacing: 3) {
                    Text(displayTarget(line))
                        .font(.system(size: style.fontSize, weight: .medium))
                        .foregroundStyle(line.target.isEmpty && !line.streaming
                                         ? Color.secondary : style.textColor)
                        .multilineTextAlignment(style.alignment.swiftUI)
                        .outlinedIfNeeded(style.outline)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        // 草稿译文 → 整句译文、精修替换：交叉淡化，不硬切
                        .crossfadeText(line.target)
                    if line.streaming {
                        LiveCaret(height: style.fontSize * 0.95, color: Theme.teal)
                            .alignmentGuide(.lastTextBaseline) { $0[.bottom] - 2 }
                    }
                }
            }
            // 钉在这句上的随堂笔记，跟在句子下面
            ForEach(notes) { note in
                Label(note.text, systemImage: "pencil")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.teal)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: style.alignment.frameAlignment)
        .background(alignment: .leading) {
            // 标过的句子左侧一道色条：一眼看出哪里标了
            if let first = MarkKind.flags.first(where: { flags.contains($0) }) {
                Capsule(style: .continuous)
                    .fill(first.color.opacity(0.75))
                    .frame(width: 3)
                    .padding(.vertical, 2)
                    .offset(x: -12)
                    .transition(.opacity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Theme.teal.opacity(store.highlightedLine == line.id ? 0.12 : 0))
                .padding(-6)
        )
        .overlay(alignment: .topTrailing) {
            if store.hoveredLine == line.id {
                MarkToggleRow(active: flags) { kind in store.toggleMark(kind, seq: line.id) }
                    .offset(y: -4)
                    .transition(.opacity)
            }
        }
        .animation(Motion.ifAllowed(Motion.snappy), value: flags)
        .animation(Motion.swap, value: store.hoveredLine == line.id)
        .animation(Motion.swap, value: store.highlightedLine == line.id)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { store.hoveredLine = line.id } else if store.hoveredLine == line.id { store.hoveredLine = nil }
        }
        .contextMenu {
            ForEach(MarkKind.flags) { kind in
                Button(flags.contains(kind) ? "取消「\(kind.label)」" : "标为「\(kind.label)」") {
                    store.toggleMark(kind, seq: line.id)
                }
            }
            Divider()
            Button("复制译文") { Clipboard.copy(line.target) }
                .disabled(line.target.isEmpty)
            Button("复制原文") { Clipboard.copy(line.source) }
            Button("复制双语") { Clipboard.copy(line.source + "\n" + line.target) }
        }
    }

    /// 草稿行：正在说的那句。降低不透明度 + 末尾闪烁光标表示"还没说完"。
    /// 不用斜体：中文没有真斜体，系统会硬拉成歪字，难看也难读。
    private func draftRow(_ draft: ClassStore.Line) -> some View {
        VStack(alignment: style.alignment.horizontal, spacing: 4) {
            Text(" ")
                .font(.system(size: 10))
                .hidden()       // 与定稿行的时间戳行对齐，草稿变定稿时不跳位
            if settings.outputMode != .translationOnly {
                HStack(alignment: .lastTextBaseline, spacing: 3) {
                    Text(draft.source)
                        .font(.system(size: style.sourceFontSize))
                        .foregroundStyle(style.sourceColor.opacity(0.8))
                        .multilineTextAlignment(style.alignment.swiftUI)
                        .fixedSize(horizontal: false, vertical: true)
                    if settings.outputMode == .sourceOnly || draft.target.isEmpty {
                        LiveCaret(height: style.sourceFontSize, color: Theme.teal)
                    }
                }
            }
            if settings.outputMode != .sourceOnly, !draft.target.isEmpty {
                HStack(alignment: .lastTextBaseline, spacing: 3) {
                    Text(draft.target)
                        .font(.system(size: style.fontSize, weight: .medium))
                        .foregroundStyle(style.textColor.opacity(0.62))
                        .multilineTextAlignment(style.alignment.swiftUI)
                        .fixedSize(horizontal: false, vertical: true)
                    LiveCaret(height: style.fontSize * 0.95, color: Theme.teal)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: style.alignment.frameAlignment)
    }

    // MARK: - 空态

    private var emptyState: some View {
        Group {
            if store.phase == .listening || store.phase == .starting {
                listeningState
            } else {
                readyState
            }
        }
        .animation(Motion.swap, value: store.phase == .listening)
    }

    /// 已经在听、还没出第一句：别再显示"准备好开始"和一个灰掉的按钮
    private var listeningState: some View {
        VStack(spacing: 14) {
            AudioBars()
            Text(store.phase == .starting ? "正在启动…" : "正在聆听")
                .font(.system(size: 26, weight: .semibold))
            Text(store.engineNotice ?? (store.phase == .starting
                 ? "马上就好"
                 : "\(store.sourceKind.label) · 老师一开口，字幕和译文就会出现在这里"))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 400)
        .padding(.bottom, 40)
        .transition(.opacity)
    }

    private var readyState: some View {
        VStack(spacing: 14) {
            AudioBars()

            Text("准备好开始听课")
                .font(.system(size: 26, weight: .semibold))

            Text(store.languageLabel + " · " + store.engineLabel)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)

            Button {
                store.start()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "play.fill").font(.system(size: 11, weight: .bold))
                    Text("开始听课").font(.system(size: 13.5, weight: .semibold))
                }
            }
            .buttonStyle(PillButtonStyle(fill: Theme.teal, horizontal: 24, vertical: 11))
            .disabled(!store.canStart)
            .padding(.top, 4)

            Text(store.sourceKind.hint + " · ⌥⌘R 随时开始或停止")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)

            if let hint = serviceHint {
                Text(hint)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 400)
        .padding(.bottom, 40)
        .transition(.opacity)
    }

    private var serviceHint: String? {
        if store.phase == .failed { return store.lastError.isEmpty ? nil : store.lastError }
        if !store.canStart && store.lines.isEmpty && !store.serviceReady {
            // 服务真起不来时说实话，不要一直显示「正在启动」
            if store.serviceStatus.hasPrefix("服务异常") || store.serviceStatus == "服务未启动" {
                return store.serviceStatus + "。退出 aula 再打开试试；还不行就点菜单栏 aula 图标看服务日志"
            }
            return "服务正在启动，稍等一下…"
        }
        return nil
    }

    private var background: some View {
        Rectangle().fill(.ultraThinMaterial)
    }
}


// MARK: - 窗口工具栏

/// 上课窗口的工具栏内容。挂在系统原生 NSToolbar 上（见 main.swift 的 ClassToolbar）：
/// 放进标题栏区域的普通 SwiftUI 控件点不动（标题栏会截走点击），工具栏项才能点。
struct ClassToolbarView: View {
    enum Part { case leading, trailing }

    @ObservedObject var store: ClassStore
    @ObservedObject var settings: AppSettings
    @ObservedObject var providerStore: ProviderStore
    var part: Part

    var body: some View {
        switch part {
        case .leading: leading
        case .trailing: trailing
        }
    }

    private var leading: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                StatusDot(color: store.phase.color(serviceReady: store.serviceReady),
                          live: store.phase == .listening)
                Text(store.phase.label(serviceReady: store.serviceReady))
                    .font(.system(size: 12, weight: .medium))
                    .crossfadeText(store.phase.label(serviceReady: store.serviceReady))
                if store.phase == .listening {
                    Text(store.elapsedLabel)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 6)
            .animation(Motion.snappy, value: store.phase == .listening)
            languageMenu
        }
        .fixedSize()
    }

    private var trailing: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "waveform").font(.system(size: 10, weight: .medium))
                Text(store.engineLabel).font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Theme.teal)
            .help("识别引擎（在设置 → 转写里切换）")
            translationMenu
            Button {
                store.showNotesPanel.toggle()
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.showNotesPanel ? Theme.teal : Color.secondary)
                    .frame(width: 26, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(store.showNotesPanel ? "收起笔记栏（⌘J）" : "显示笔记栏（⌘J）")
        }
        .padding(.horizontal, 6)
        .fixedSize()
    }


    /// 语言菜单：自动识别（同时听几种候选语言，按讲话自动切换）或固定一种
    private var languageMenu: some View {
        Menu {
            if settings.engineKind != .apple {
                Text("自动识别语言只在「Apple 语音」引擎下可用")
            }
            Picker("识别语言", selection: $settings.autoDetectLanguage) {
                Text("自动识别讲的是哪种语言").tag(true)
                Text("固定一种语言").tag(false)
            }
            .pickerStyle(.inline)

            if settings.autoDetectLanguage {
                Section("候选语言（最多 \(SpokenLanguage.maxCandidates) 种，越少越准越省电）") {
                    ForEach(SpokenLanguage.all) { language in
                        Toggle(language.name, isOn: candidateBinding(language))
                            .disabled(!canToggleCandidate(language))
                    }
                }
                Divider()
                Toggle("认出语言后只听这一种（省电）", isOn: $settings.lockDetectedLanguage)
                if store.phase == .listening, store.autoDetecting {
                    Button(store.languageLocked ? "重新识别语言" : "正在识别语言…") { store.relistenLanguage() }
                        .disabled(!store.languageLocked)
                }
            } else {
                Picker("语言", selection: $settings.fixedLanguage) {
                    ForEach(SpokenLanguage.all) { language in
                        Text(language.name).tag(language.id)
                    }
                }
                .pickerStyle(.inline)
            }
            if store.phase == .listening {
                Divider()
                Text("语言设置的改动在下次开始听课时生效")
            }
        } label: {
            HStack(spacing: 5) {
                Text(store.languageLabel)
                    .font(.system(size: 12, weight: .medium))
                    .crossfadeText(store.languageLabel)
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(settings.autoDetectLanguage
              ? (store.languageLocked
                 ? "已认准是\(store.spokenLanguage.name)，只听这一种；听着像换了语言会自己重新识别"
                 : "自动识别：同时听 \(settings.listeningLanguages.map(\.name).joined(separator: "、"))，按讲话自动切换")
              : "固定识别 \(settings.listeningLanguages.first?.name ?? "")")
    }

    private func candidateBinding(_ language: SpokenLanguage) -> Binding<Bool> {
        Binding(
            get: { settings.candidateLanguages.contains(language.id) },
            set: { on in
                var list = settings.candidateLanguages
                if on {
                    if !list.contains(language.id) { list.append(language.id) }
                } else {
                    list.removeAll { $0 == language.id }
                }
                settings.candidateLanguages = list
            })
    }

    /// 至少留一种；满 4 种时没勾的不能再勾
    private func canToggleCandidate(_ language: SpokenLanguage) -> Bool {
        let picked = settings.candidateLanguages.contains(language.id)
        if picked { return settings.candidateLanguages.count > 1 }
        return settings.candidateLanguages.count < SpokenLanguage.maxCandidates
    }

    /// 翻译菜单：用系统 Picker，勾选标记是原生的，不再手拼 "✓ "
    private var translationMenu: some View {
        Menu {
            Picker("翻译引擎", selection: Binding(
                get: { settings.translationEngine },
                set: { engine in
                    settings.translationEngine = engine
                    if engine == .server { providerStore.refresh() }
                })) {
                Text("Apple 本地").tag(AppSettings.TranslationEngine.apple)
                Text("服务端（LLM/MT）").tag(AppSettings.TranslationEngine.server)
            }
            .pickerStyle(.inline)

            if settings.translationEngine == .apple {
                Picker("大模型精修", selection: $settings.llmRefine) {
                    Text("关：直接翻译，译文不再变").tag(false)
                    Text("开：先出译文，约 2 秒后换成更准的").tag(true)
                }
                .pickerStyle(.inline)
            }

            if settings.translationEngine == .server {
                if providerStore.providers.isEmpty {
                    Text("服务启动后可用")
                } else {
                    Picker("服务商", selection: Binding(
                        get: { providerStore.currentProvider },
                        set: { providerStore.select(provider: $0) })) {
                        ForEach(providerStore.providers) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    .pickerStyle(.inline)
                    Picker("模型", selection: Binding(
                        get: { providerStore.currentModel },
                        set: { providerStore.selectModel($0) })) {
                        ForEach(providerStore.modelsForCurrent, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "character.bubble").font(.system(size: 10))
                Text(translateLabel).font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换翻译引擎、精修与模型")
        .onAppear { providerStore.refresh() }
    }

    /// 工具条上显示当前翻译来源：Apple 本地 或 服务商/模型
    private var translateLabel: String {
        if settings.translationEngine == .apple { return settings.llmRefine ? "Apple 本地 · 精修" : "Apple 本地" }
        if providerStore.currentModel.isEmpty {
            return providerStore.currentProvider.isEmpty ? "翻译模型" : providerStore.currentProvider
        }
        return providerStore.currentModel
    }

}

// MARK: - 主题与装饰

enum Theme {
    /// 主色取自 AirTranslate 的主按钮（青绿），整站只用这一个强调色。
    /// 深色模式要提亮一档——原色在深背景上会糊成一团，对比度不够。
    static let teal = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.42, green: 0.76, blue: 0.78, alpha: 1)
            : NSColor(srgbRed: 0.29, green: 0.60, blue: 0.62, alpha: 1)
    })

    /// 分段控件选中项的底色。浅色下是白色凸起（比背景亮），
    /// 深色下 `controlBackgroundColor` 会和背景糊在一起，改用亮白半透明。
    static let segmentSelected = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.18)
            : NSColor.white
    })
}

/// 空态的音频可视化：一排会呼吸的竖条。
/// 用 Canvas 直接画：之前 14 个 Capsule 视图每帧都触发整棵视图树重排，
/// 空闲时 aula 占 17% CPU；画布尺寸固定，只重绘不重排。
private struct AudioBars: View {
    /// 窗口不在前台时停住：平时 aula 多半待在后台，没必要一直重绘
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0,
                                paused: Motion.reduced || activeState == .inactive)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { graphics, size in
                let count = 14
                let barWidth: CGFloat = 3
                let gap: CGFloat = 3
                let total = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
                var x = (size.width - total) / 2
                for index in 0..<count {
                    let phase = t * 2.1 + Double(index) * 0.55
                    let height = 6 + abs(sin(phase)) * 22
                    let rect = CGRect(x: x, y: (size.height - height) / 2, width: barWidth, height: height)
                    graphics.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2),
                                  with: .color(Theme.teal.opacity(0.5)))
                    x += barWidth + gap
                }
            }
        }
        .frame(width: 90, height: 30)
        .accessibilityHidden(true)
    }
}

/// 听课记录结果窗：生成中给进度，成功后能复制或落盘。
/// 服务端产出是带 YAML frontmatter 的 Markdown，直接扔进 Obsidian 就能用。
struct DigestSheet: View {

    @ObservedObject var store: ClassStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("听课记录")
                    .font(.system(size: 14, weight: .semibold))
                if store.digestBusy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if store.digest != nil {
                    Button("复制") { copyToPasteboard() }
                    Button("保存…") { saveToFile() }
                }
                Button("关闭") { store.showDigestSheet = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().opacity(0.4)

            content
        }
        .frame(width: 740, height: 560)
    }

    @ViewBuilder
    private var content: some View {
        if let digest = store.digest {
            ScrollView {
                Text(digest)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        } else if let error = store.digestError {
            VStack(alignment: .leading, spacing: 8) {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                Text("这节课的转写仍然在库里，不会丢。修好网关后重新点一次「生成听课记录」即可。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在分块抽取再全局合成，通常十几秒…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func copyToPasteboard() {
        guard let digest = store.digest else { return }
        Clipboard.copy(digest)
    }

    private func saveToFile() {
        guard let digest = store.digest else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "听课记录.md"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? digest.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}


/// 文字描边。SwiftUI 没有真正的描边 API，用四向零半径阴影近似——
/// 在亮背景（幻灯片、白底 PDF）上，这比换字色更可靠。
private struct OutlineModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .shadow(color: .black.opacity(0.85), radius: 0, x: 1.2, y: 0)
                .shadow(color: .black.opacity(0.85), radius: 0, x: -1.2, y: 0)
                .shadow(color: .black.opacity(0.85), radius: 0, x: 0, y: 1.2)
                .shadow(color: .black.opacity(0.85), radius: 0, x: 0, y: -1.2)
        } else {
            content
        }
    }
}

extension View {
    func outlinedIfNeeded(_ enabled: Bool) -> some View {
        modifier(OutlineModifier(enabled: enabled))
    }
}

/// 判断用户是不是手动离开了底部（macOS 15+ 才有滚动阶段 API；更老的系统一直跟随）。
/// 只在**用户拖动/滚轮结束**时更新，程序自己滚动和内容变高都不算，避免误判。
private struct FollowTracker: ViewModifier {
    @Binding var following: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollPhaseChange { oldPhase, newPhase, context in
                guard newPhase == .idle,
                      oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating else { return }
                let geometry = context.geometry
                let distance = geometry.contentSize.height
                    - (geometry.contentOffset.y + geometry.containerSize.height)
                following = distance < 120
            }
        } else {
            content
        }
    }
}

/// 上课窗口的原生工具栏：左边状态 + 语言，右边识别引擎 + 翻译。
/// 每一组是一个工具栏项，内容是 SwiftUI（NSHostingView），按内容自适应宽度。
final class ClassToolbar: NSObject, NSToolbarDelegate {
    private static let leadingID = NSToolbarItem.Identifier("aula.class.leading")
    private static let trailingID = NSToolbarItem.Identifier("aula.class.trailing")

    let toolbar = NSToolbar(identifier: "aula.class.toolbar")
    private let leadingView: NSView
    private let trailingView: NSView

    init(store: ClassStore, settings: AppSettings, providerStore: ProviderStore) {
        let leading = NSHostingView(rootView: ClassToolbarView(store: store, settings: settings,
                                                               providerStore: providerStore, part: .leading))
        let trailing = NSHostingView(rootView: ClassToolbarView(store: store, settings: settings,
                                                                providerStore: providerStore, part: .trailing))
        if #available(macOS 13.3, *) {
            leading.sizingOptions = [.intrinsicContentSize]
            trailing.sizingOptions = [.intrinsicContentSize]
        }
        leadingView = leading
        trailingView = trailing
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.leadingID, .flexibleSpace, Self.trailingID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.view = itemIdentifier == Self.leadingID ? leadingView : trailingView
        item.visibilityPriority = .high
        return item
    }
}
