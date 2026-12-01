import Foundation
import AVFoundation
import Combine
import SwiftUI
import Translation

/// 课堂状态与录音。UI 只管读这里的 `@Published`，不碰音频和网络。
///
/// 线程模型：AVAudioEngine 的 tap 在实时线程，网络回调在任意线程，
/// 所有对 `@Published` 的写入都回到主线程——SwiftUI 只接受主线程变更。
final class ClassStore: ObservableObject {

    struct Line: Identifiable {
        let id: Int          // 服务端 seq，草稿行用负数占位
        var source: String
        var target: String
        var refined: Bool    // 精译已覆盖粗译
        var latencyMs: Int
        var at: Date
        /// 译文还在流式到达——界面据此在末尾画一个光标，让人知道"还没写完"
        var streaming: Bool = false
        /// 说话人标签（A/B/C）。轻量聚类算出来的，空表示没判断出来。
        var speaker: String = ""
        /// 在整节课时间轴上的起止（毫秒），和录音对齐
        var startMs: Int = 0
        var endMs: Int = 0

        /// 复用同一个 formatter：列表长起来后每行 new 一个是明显的浪费
        private static let timeFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return formatter
        }()

        var timeLabel: String {
            Self.timeFormatter.string(from: at)
        }
    }

    enum Phase {
        case idle, starting, listening, stopping, failed
    }

    /// 声音从哪来。网课声音在电脑里播（Zoom/Teams/网页），麦克风收不到——
    /// 这是 0.7 版本就踩过的坑，原生版把这条选择做进界面。
    enum SourceKind: String, CaseIterable, Identifiable {
        case microphone, systemAudio
        var id: String { rawValue }
        var label: String {
            switch self {
            case .microphone: return "麦克风"
            case .systemAudio: return "系统声音"
            }
        }
        /// 控制条上的短名，对齐 AirTranslate 的「Mac 音频 / 麦克风」
        var shortLabel: String {
            switch self {
            case .microphone: return "麦克风"
            case .systemAudio: return "Mac 音频"
            }
        }
        var hint: String {
            switch self {
            case .microphone: return "线下课：收教室里老师的声音"
            case .systemAudio: return "网课：直接收 Zoom / Teams / 网页里的声音，戴耳机也行（需屏幕录制权限）"
            }
        }
    }

    /// 音源选择要记住：之前每次重启都回到「麦克风」，用系统声音听网课的人每次都得重选
    @Published var sourceKind: SourceKind = SourceKind(
        rawValue: UserDefaults.standard.string(forKey: "aula.sourceKind") ?? "") ?? .microphone {
        didSet { UserDefaults.standard.set(sourceKind.rawValue, forKey: "aula.sourceKind") }
    }
    @Published private(set) var phase: Phase = .idle
    /// 服务侧状态：与听课状态分开，服务还在起的时候界面要能自己变，
    /// 不能等用户碰一下控件才重绘。
    @Published private(set) var serviceStatus = "服务启动中…"
    @Published private(set) var serviceReady = false
    /// 真实语言对（来自 /api/health），空态副标题用它而不是硬编码
    @Published private(set) var languagePair = "西班牙语 → 中文"
    /// 服务端配置的转写 provider，就绪后立刻可显示（不必等 WebSocket）
    @Published private(set) var healthAsr = ""
    @Published private(set) var lines: [Line] = []
    /// 草稿的"真值"：识别器/翻译给到哪就是哪（约 1 秒跳一次，一次蹦好几个词）。
    @Published private(set) var draft: Line? { didSet { retimeSmoother(); kickSmoother() } }
    /// 界面上显示的草稿：从当前显示的文字逐字追向 `draft`（约 0.4 秒追平），
    /// 让字幕像打字一样连续流出，而不是一秒一跳。主界面和悬浮字幕都看这个。
    @Published private(set) var displayDraft: Line?
    private var smoothTimer: Timer?
    /// 逐字速度（字/秒）与小数进位：每来一批新字，就按"约 1 秒匀速打完"重新定速，
    /// 正好接上识别器下一次更新——字是连续流出来的，而不是 0.4 秒打完再停 0.6 秒。
    private var sourceSpeed = 14.0
    private var targetSpeed = 8.0
    private var sourceCarry = 0.0
    private var targetCarry = 0.0
    /// 主界面是否跟随最新一句自动滚动（用户往上翻就暂停）。放这里而不是视图 @State，原因同下。
    @Published var followLatest = true
    @Published private(set) var statusText = "未开始"
    @Published private(set) var sessionTitle = ""
    @Published private(set) var asrLabel = ""

    /// 正在听的语言（自动识别时随讲话切换）
    @Published private(set) var spokenLanguage: SpokenLanguage = .spanish
    /// 这次听课是不是在自动识别语言
    @Published private(set) var autoDetecting = false
    /// 自动识别已经认准语言、只留一种识别器在听
    @Published private(set) var languageLocked = false

    /// 工具条上的语言对：Apple 引擎显示当前语言（自动识别时前面加「自动」）
    var languageLabel: String {
        guard settings.engineKind == .apple else { return languagePair }
        let source = phase == .listening || phase == .starting
            ? spokenLanguage
            : settings.listeningLanguages.first ?? .spanish
        let pair = source.isTarget ? "中文（不翻译）" : "\(source.name) → 中文"
        guard settings.autoDetectLanguage else { return pair }
        return (languageLocked && phase == .listening ? "已认准 · " : "自动 · ") + pair
    }

    /// 界面上显示的识别引擎名：Apple 引擎不走 whisper，别显示服务端的 whisper 型号
    var engineLabel: String {
        if settings.engineKind == .apple { return "Apple 语音" }
        if !asrLabel.isEmpty { return asrLabel }
        if !healthAsr.isEmpty { return healthAsr }
        return serviceReady ? "未连接" : "启动中"
    }
    @Published private(set) var lastError: String = ""
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var digest: String?
    @Published private(set) var digestBusy = false
    @Published private(set) var digestError: String?
    /// 界面上的 sheet 开关。
    /// 放这里而不是视图里的 `@State`：只有 Command Line Tools 时没有 SwiftUIMacros 插件，
    /// `@State`/`@StateObject` 会直接编译失败（`plugin for module 'SwiftUIMacros' not found`）；
    /// `@Published` 是 propertyWrapper，不需要宏。
    @Published var showDigestSheet = false

    /// 有转写、没在录音、没在生成 → 才能出听课记录
    var canMakeDigest: Bool {
        currentSessionId != nil && !lines.isEmpty && !digestBusy && phase != .listening && phase != .starting
    }

    /// 当前这节课的 id。两条链路（Apple / whisper）各自建课堂，这里记"最近一次真正开始或载入的是哪节"——
    /// 之前写成 appleSessionId ?? sessionId，换到 whisper 引擎后会一直指向旧的 Apple 课堂，标记全进了别的课。
    @Published private(set) var currentSessionId: String?

    // MARK: 随堂标记与笔记

    /// 录音与时间轴（每句的 start_ms、每条标记的 at_ms 都按它记）
    let recorder = ClassRecorder()
    @Published private(set) var marks: [ClassMark] = []
    /// 笔记输入框的内容（放这里而不是 @State，原因见 showDigestSheet）
    @Published var noteDraft = ""
    @Published var showNotesPanel: Bool = UserDefaults.standard.object(forKey: "aula.showNotesPanel") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showNotesPanel, forKey: "aula.showNotesPanel") }
    }
    /// 鼠标悬停的那句：⌘1/2/3 优先标它，否则标最新一句
    @Published var hoveredLine: Int?
    /// 让字幕列表滚到某句（点笔记里的时间时用）
    @Published var scrollTarget: Int?
    /// 识别引擎的说明（第一次用在下载语音模型等），听课空态里显示
    @Published var engineNotice: String?

    /// 刚下课（停止后有内容）：上课界面底部提示「课后复习与 AI 分析」
    @Published var justFinished = false

    /// 转录库里删了某节课：如果正是当前这节，忘掉它，下次开始新建（之前会一直往已删的 id 里写，整节课静默丢失）
    func forgetSession(_ id: String) {
        guard currentSessionId == id || appleSessionId == id || sessionId == id else { return }
        stopImmediately()
        if appleSessionId == id { appleSessionId = nil }
        if sessionId == id { sessionId = nil }
        currentSessionId = nil
        keepSessionOnce = false
        if Self.lastSessionId == id { Self.lastSessionId = nil }
        lines = []
        marks = []
        justFinished = false
    }

    /// 没装 Apple 翻译语言包时的提醒（上课界面顶部橙色条）
    @Published var translationWarning: String?

    /// 开课前查一下翻译语言包：没装的话 macOS 26 的直建会话不会弹下载框，整节课只会出原文
    private func checkTranslationPacks() {
        guard settings.translationEngine == .apple, #available(macOS 26.0, *) else { return }
        let sources = settings.listeningLanguages.filter { !$0.isTarget }
        Task { @MainActor [weak self] in
            var missing: [String] = []
            for language in sources {
                let status = await LanguageAvailability().status(from: Locale.Language(identifier: language.translationCode),
                                                                 to: Locale.Language(identifier: "zh-Hans"))
                if status != .installed { missing.append(language.name) }
            }
            self?.translationWarning = missing.isEmpty ? nil
                : "没装 Apple 翻译语言包（\(missing.joined(separator: "、"))→中文），会只出原文。去 系统设置 → 通用 → 语言与地区 → 翻译语言 下载，联网一次就好"
        }
    }

    /// 退出 app 时调用：录音必须同步收尾，否则文件头没写、这段打不开
    func shutdown() {
        if phase == .listening || phase == .starting { flushDraft() }
        recorder.finish(wait: true)
        keepDisplayAwake(false)
    }

    /// 点笔记跳过去时，那句闪一下底色
    @Published private(set) var highlightedLine: Int?

    func reveal(seq: Int) {
        scrollTarget = seq
        highlightedLine = seq
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            if self?.highlightedLine == seq { self?.highlightedLine = nil }
        }
    }

    /// 标完之后底部冒一下的提示
    @Published private(set) var markToast: String?
    private var toastWork: DispatchWorkItem?
    /// 从转录库「继续这节课」后，下一次开始必须接着这节，不能按"每次新建课堂"开新的
    private var keepSessionOnce: Bool {
        get { keepSessionUntil.map { $0 > Date() } ?? false }
        set { keepSessionUntil = newValue ? Date().addingTimeInterval(3 * 3600) : nil }
    }
    /// 「接着这节课」只在 3 小时内有效：隔天再开始就是新的一节，不再接进旧课
    private var keepSessionUntil: Date?
    /// 正在说的这句大约从时间轴哪里开始（草稿第一次冒出来时记下）
    private var sentenceStartMs: Int?
    private var tempMarkId = -1

    func kinds(for seq: Int) -> Set<MarkKind> {
        Set(marks.filter { $0.seq == seq && $0.kind != .note }.map(\.kind))
    }

    /// 键盘标记的目标：跟着最新一句时永远标最新那句；用户往上翻着看旧句时，才标鼠标停着的那句。
    /// （字幕自动滚动时鼠标没动，悬停状态不会更新——那时用悬停会标到早就滚走的旧句。）
    private var markTargetSeq: Int? {
        if !followLatest, let hoveredLine, lines.contains(where: { $0.id == hoveredLine }) { return hoveredLine }
        return lines.last?.id
    }

    /// 全局 ⌃⌥1/2/3：人在别的应用里，看不到界面——只加不取消（按两下不会把刚打的标记又取消掉），
    /// 结果用屏幕顶部的小提示告诉用户
    func markFromAnywhere(_ kind: MarkKind) {
        if markLatestOrPending(kind) {
            onGlobalFeedback?(kind, "已标「\(kind.label)」 正在说的这句")
            return
        }
        guard currentSessionId != nil, let seq = lines.last?.id else {
            onGlobalFeedback?(kind, "还没有句子可以标")
            return
        }
        if marks.contains(where: { $0.seq == seq && $0.kind == kind }) {
            onGlobalFeedback?(kind, "这句已经标过「\(kind.label)」")
            return
        }
        toggleMark(kind, seq: seq)
        let line = lines.last.map { $0.target.isEmpty ? $0.source : $0.target } ?? ""
        onGlobalFeedback?(kind, "已标「\(kind.label)」 \(String(line.prefix(28)))")
    }

    /// 老师正在说的那句还在草稿里（要等下一句冒头才定稿）：这时按标记，标的是这句，定稿后补上
    private var pendingMarks: [MarkKind] = []

    /// 跟随最新时按标记：有正在说的半句就挂到它身上，否则标最新一句
    private func markLatestOrPending(_ kind: MarkKind) -> Bool {
        guard phase == .listening, let draft, draft.source.contains(where: { $0.isLetter }) else { return false }
        if !pendingMarks.contains(kind) { pendingMarks.append(kind) }
        flashToast("已标「\(kind.label)」· 这句说完就记上")
        return true
    }

    private func applyPendingMarks(to seq: Int) {
        let kinds = pendingMarks
        pendingMarks = []
        for kind in kinds where !marks.contains(where: { $0.seq == seq && $0.kind == kind }) {
            toggleMark(kind, seq: seq)
        }
    }

    /// 全局标记的反馈（main.swift 接一个屏幕顶部的小提示窗）
    var onGlobalFeedback: ((MarkKind, String) -> Void)?

    /// ⌘1/⌘2/⌘3、悬停按钮、右键菜单都走这里。再按一次取消。
    func toggleMark(_ kind: MarkKind, seq explicit: Int? = nil) {
        guard let sid = currentSessionId else {
            flashToast("还没有课堂：先开始听课")
            return
        }
        if explicit == nil, followLatest, markLatestOrPending(kind) { return }
        guard let seq = explicit ?? markTargetSeq else {
            flashToast("还没有句子可以标")
            return
        }
        if let existing = marks.first(where: { $0.seq == seq && $0.kind == kind }) {
            withAnimation(Motion.ifAllowed(Motion.snappy)) { marks.removeAll { $0.id == existing.id } }
            flashToast("已取消「\(kind.label)」")
            if existing.id > 0 {
                let url = baseURL + "/api/sessions/\(sid)/marks/\(existing.id)"
                DispatchQueue.global(qos: .utility).async { _ = Sidecar.deleteAny(url) }
            }
            return
        }
        let atMs = lines.first(where: { $0.id == seq }).map { $0.startMs } ?? recorder.nowMs
        let placeholder = ClassMark(id: nextTempId(), seq: seq, kind: kind, text: "", atMs: atMs)
        withAnimation(Motion.ifAllowed(Motion.snappy)) { marks.append(placeholder) }
        flashToast("已标「\(kind.label)」· \(Timecode.label(atMs))")
        saveMark(placeholder, sid: sid)
    }

    /// 随手记一笔：钉在当前时间和最新一句上
    func addNote() {
        let text = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let sid = currentSessionId else {
            flashToast("还没有课堂：先开始听课再记")
            return
        }
        let live = phase == .listening || phase == .starting
        let atMs = live ? recorder.nowMs : (lines.last?.startMs ?? 0)
        let note = ClassMark(id: nextTempId(), seq: lines.last?.id, kind: .note, text: text, atMs: atMs)
        withAnimation(Motion.ifAllowed(Motion.arrive)) { marks.append(note) }
        noteDraft = ""
        saveMark(note, sid: sid)
    }

    func deleteMark(_ mark: ClassMark) {
        withAnimation(Motion.ifAllowed(Motion.snappy)) { marks.removeAll { $0.id == mark.id } }
        guard let sid = currentSessionId, mark.id > 0 else { return }
        let url = baseURL + "/api/sessions/\(sid)/marks/\(mark.id)"
        DispatchQueue.global(qos: .utility).async { _ = Sidecar.deleteAny(url) }
    }

    private func nextTempId() -> Int {
        tempMarkId -= 1
        return tempMarkId
    }

    private func saveMark(_ mark: ClassMark, sid: String) {
        var payload: [String: Any] = ["kind": mark.kind.rawValue, "text": mark.text, "at_ms": mark.atMs]
        if let seq = mark.seq { payload["seq"] = seq }
        let url = baseURL + "/api/sessions/\(sid)/marks"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let saved = Sidecar.post(url, payload: payload).flatMap(ClassMark.init(json:))
            DispatchQueue.main.async {
                guard let self, let index = self.marks.firstIndex(where: { $0.id == mark.id }) else {
                    // 存上之前用户已经取消了：服务端那条也删掉
                    if let saved { DispatchQueue.global().async { _ = Sidecar.deleteAny(url + "/\(saved.id)") } }
                    return
                }
                if let saved {
                    self.marks[index].id = saved.id
                } else {
                    AppLog.write("marks: 保存失败（服务没响应），这条只在本次界面里")
                }
            }
        }
    }

    private func loadMarks(_ items: [[String: Any]]?) {
        marks = (items ?? []).compactMap(ClassMark.init(json:))
    }

    private func flashToast(_ text: String) {
        toastWork?.cancel()
        withAnimation(Motion.ifAllowed(Motion.arrive)) { markToast = text }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(Motion.ifAllowed(Motion.swap)) { self?.markToast = nil }
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    /// 两路音频（麦克风 / 系统声音）都先过这里：录音、走时间轴，再交给识别
    private func captured(_ samples: [Int16]) {
        recorder.append(samples)
        if settings.engineKind == .apple {
            feedApple(samples)
        } else {
            vad.feed(samples: samples)
        }
    }

    private func beginRecorder(sid: String) {
        recorder.begin(sessionId: sid, baseURL: baseURL, save: settings.saveRecording)
        vad.baseMs = Double(recorder.offsetMs)
        sentenceStartMs = nil
    }

    /// 听课中途出错：先把采集、识别、录音全关掉——之前只把状态置成「失败」，麦克风 tap 还挂着，
    /// 再按开始会给同一个输入节点装第二个 tap 直接崩溃。正在说的半句保存下来；下次开始接着这节课。
    private func failListening(_ message: String) {
        if phase == .listening || phase == .starting { flushDraft() }
        teardownCapture()
        if currentSessionId != nil { keepSessionOnce = true }
        setPhase(.failed, message)
    }

    /// 停止/出错时还在草稿里的最后一句：Apple 引擎要等下一次停顿才定稿，直接停就丢了
    private func flushDraft() {
        guard settings.engineKind == .apple, let tail = draft?.source,
              tail.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        let placeholder = draftPlaceholder(for: tail)
        commitAppleLine(tail, placeholder: placeholder)
        sentenceStreamer.reset()
        draft = nil
    }

    /// 立刻停（不等服务端排空）：听课中途点「继续这节课」时用
    private func stopImmediately() {
        guard phase == .listening || phase == .starting else { return }
        flushDraft()
        teardownCapture()
        realtime.disconnect()
        draft = nil
        phase = .idle
        statusText = "已停止"
    }

    /// 听课时不让显示器睡：用电池时 2 分钟不碰电脑屏幕就黑了，字幕看不到
    private var awakeActivity: NSObjectProtocol?

    private func keepDisplayAwake(_ on: Bool) {
        if on, awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated], reason: "正在听课")
        } else if !on, let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
    }

    /// 戴上/摘下 AirPods、插拔耳机、换输入设备：AVAudioEngine 会自己停下，tap 再也收不到声音。
    /// 不处理的话界面一直显示「正在听课」，后面全是空白。这里按新设备的格式重装 tap、重启引擎。
    private var configObserver: NSObjectProtocol?

    private func watchInputDevice() {
        guard configObserver == nil else { return }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.restartMicrophone()
        }
    }

    private func restartMicrophone() {
        guard (phase == .listening || phase == .starting), sourceKind == .microphone, micTapInstalled else { return }
        AppLog.write("mic: 输入设备变了，重新接麦克风")
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        micTapInstalled = false
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            failListening("麦克风断开了：没有可用的输入设备。插回麦克风后按 ⌥⌘R 接着听（还是这节课）")
            return
        }
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: format, to: target)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.handleTap(buffer, target: target)
        }
        micTapInstalled = true
        do {
            engine.prepare()
            try engine.start()
            flashToast("换了麦克风，已接上")
        } catch {
            failListening("换麦克风后没能重新启动：\(error.localizedDescription)。按 ⌥⌘R 接着听（还是这节课）")
        }
    }

    /// 入库用的时间与编号
    private func timing(_ seq: Int) -> [String: Any] {
        guard let line = lines.first(where: { $0.id == seq }) else { return ["seq": seq] }
        return ["seq": seq, "start_ms": line.startMs, "end_ms": line.endMs]
    }

    private let sidecar: Sidecar
    let settings: AppSettings
    let style: CaptionStyle
    let speech: SpeechOutput
    private let realtime = RealtimeClient()
    /// Apple 语音识别（可选引擎）。它不需要 VAD 切句，框架自己分段。
    private let appleSpeech = AppleSpeech()
    /// macOS 26+ 的 SpeechAnalyzer 引擎（AirTranslate 用的同一套）。
    /// 首字能到 0.1s，但识别准确率不如 whisper beam=5，所以作为可选引擎。
    @available(macOS 26.0, *)
    private lazy var appleSpeechV2 = AppleSpeechV2()
    /// 当前是否走 V2（macOS 26+ 默认走 V2）
    private var useAppleV2: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
    /// Apple 本地翻译（macOS 15+）。懒加载：老系统上不该因为引用它就崩。
    @available(macOS 15.0, *)
    private var appleTranslator: AppleTranslator { AppleTranslator.shared }
    private var appleSessionId: String?
    private var appleSeq = 0
    /// V2 草稿按句切分：一句说完就定稿翻译，不等停顿
    private var sentenceStreamer = SentenceStreamer()
    /// 草稿译文节流：最多每 0.5s 翻一次正在说的那半句
    /// 草稿分段翻译状态：已冻结的词数、当前句的代号（换句作废旧结果）、按序拼接
    private var chunkFrozenWords = 0
    private var chunkGeneration = 0
    private var chunkIssued = 0
    private var chunkNextToAppend = 0
    private var chunkResults: [Int: String] = [:]
    /// 段落静音阈值可调，所以 VAD 要能按当前设置重建
    private var vad: VadSegmenter
    private let engine = AVAudioEngine()
    private let systemAudio = SystemAudioSource()
    private var converter: AVAudioConverter?
    private var micTapInstalled = false
    private var micChunks = 0
    private var micPeak = 0
    private var sessionId: String?
    private var startedAt: Date?
    private var timer: Timer?
    private var serviceCancellables: Set<AnyCancellable> = []
    private let draftKey = -1
    /// 诊断计数（VAD 触发次数）——只在诊断里读
    private(set) var segmentCount = 0
    private(set) var partialCount = 0

    var baseURL: String { sidecar.baseURL }
    var canStart: Bool { sidecar.state == .ready && (phase == .idle || phase == .failed) }
    var canStop: Bool { phase == .listening || phase == .starting }

    init(sidecar: Sidecar,
         settings: AppSettings = AppSettings(),
         style: CaptionStyle = CaptionStyle(),
         speech: SpeechOutput = SpeechOutput()) {
        self.sidecar = sidecar
        self.settings = settings
        self.style = style
        self.speech = speech
        self.vad = VadSegmenter(silenceMs: settings.paragraphSilenceMs,
                                minSpeechMs: settings.minSpeechMs,
                                maxSegmentMs: settings.maxSegmentMs,
                                partialMs: settings.transcriptionSpeed.partialMs,
                                partialWindowSeconds: settings.transcriptionSpeed.partialWindowSeconds)
        wireRealtime()
        wireVad()
        wireService()
    }

    /// 订阅服务状态。不做这件事的症状：app 刚启动时界面停在"未开始"，
    /// 服务其实已经就绪，但界面要等下一次交互才刷新。
    private func wireService() {
        sidecar.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.serviceReady = (state == .ready)
                switch state {
                case .ready:
                    self.serviceStatus = "服务就绪 · 选好声音来源后按 ⌥⌘R 开始"
                    self.refreshHealth()
                case .starting:
                    self.serviceStatus = "服务启动中…"
                case .stopping:
                    self.serviceStatus = "服务停止中…"
                case .failed:
                    let reason = self.sidecar.lastError
                    self.serviceStatus = reason.isEmpty ? "服务异常" : "服务异常：\(reason)"
                case .stopped:
                    self.serviceStatus = "服务未启动"
                }
            }
            .store(in: &serviceCancellables)
    }

    // MARK: - 开始 / 停止

    func start() {
        AppLog.write("start: 引擎=\(settings.engineKind.rawValue) 音源=\(sourceKind.rawValue) "
                     + "服务=\(sidecar.statusText) 可开始=\(canStart)")
        if settings.engineKind == .apple {
            // Apple 引擎之前从不检查麦克风权限：拒绝过的话一直显示「正在聆听」，没字幕也没提示
            guard sourceKind == .microphone else { beginAppleMode(); return }
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard granted else {
                        self.setPhase(.failed, "麦克风未授权：系统设置 → 隐私与安全性 → 麦克风，勾上 aula 后重启 app")
                        return
                    }
                    self.beginAppleMode()
                }
            }
            return
        }
        // 每次开始都按当前设置重建：用户可能刚改过段落静音阈值
        vad = VadSegmenter(silenceMs: settings.paragraphSilenceMs,
                           minSpeechMs: settings.minSpeechMs,
                           maxSegmentMs: settings.maxSegmentMs,
                           partialMs: settings.transcriptionSpeed.partialMs,
                           partialWindowSeconds: settings.transcriptionSpeed.partialWindowSeconds)
        wireVad()
        speech.resetSession()
        guard sidecar.state == .ready else {
            setPhase(.failed, "服务还没起来（\(sidecar.statusText)）")
            return
        }
        setPhase(.starting, "正在申请麦克风…")
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.setPhase(.failed, "麦克风未授权：系统设置 → 隐私与安全性 → 麦克风，勾上 aula 后重启 app")
                return
            }
            self.createSession()
        }
    }

    private func createSession() {
        // 续用上次课堂（对应 Start New Session / Keep Current Session）
        let keep = keepSessionOnce || !settings.newSessionEachStart
        keepSessionOnce = false
        if keep, let last = Self.lastSessionId,
           let detail = Sidecar.getAny(baseURL + "/api/sessions/\(last)") as? [String: Any],
           // 接口返回 {"session": {...}, "utterances": [...]}：之前读 detail["id"] 永远是空，「接着上次」从没生效过
           let sid = ((detail["session"] as? [String: Any]) ?? detail)["id"] as? String {
            sessionId = sid
            currentSessionId = sid
            let stored = (((detail["session"] as? [String: Any]) ?? detail)["title"] as? String) ?? ""
            sessionTitle = stored.isEmpty ? "继续上次课堂" : stored
            // 把已有句子填回来，界面不是空的
            loadMarks(detail["marks"] as? [[String: Any]])
            if let items = detail["utterances"] as? [[String: Any]] {
                lines = items.compactMap { item -> Line? in
                    guard let seq = item["seq"] as? Int,
                          let source = item["source"] as? String else { return nil }
                    return Line(id: seq, source: source,
                                target: (item["target"] as? String) ?? "",
                                refined: false,
                                latencyMs: (item["latency_ms"] as? Int) ?? 0,
                                at: Date(),
                                startMs: (item["start_ms"] as? Int) ?? 0,
                                endMs: (item["end_ms"] as? Int) ?? 0)
                }
            }
            realtime.connect(baseURL: baseURL, sessionId: sid)
            return
        }

        let title = Self.defaultTitle()
        guard let session = Sidecar.post(baseURL + "/api/sessions", payload: ["title": title]),
              let sid = session["id"] as? String else {
            setPhase(.failed, "建课堂失败：服务端没有响应。看「打开服务日志」确认网关是否可用")
            return
        }
        sessionId = sid
        currentSessionId = sid
        Self.lastSessionId = sid
        sessionTitle = title
        lines = []
        marks = []
        realtime.connect(baseURL: baseURL, sessionId: sid)
        // 等 ready 再开麦：服务端没准备好就发音频会被丢
    }

    /// 从转录库载入某节课继续看/继续说
    func resume(sessionID: String, title: String) {
        // 正在听课时点「继续这节课」：先停干净。之前直接改状态，采集还在跑、句子写进别的课，再按开始就崩溃
        stopImmediately()
        sessionId = sessionID
        currentSessionId = sessionID
        // Apple 引擎也接着这节课：之前只设了 sessionId，Apple 链路照样新建课堂，「继续」名不副实
        appleSessionId = sessionID
        keepSessionOnce = true
        Self.lastSessionId = sessionID
        sessionTitle = title
        if let detail = Sidecar.getAny(baseURL + "/api/sessions/\(sessionID)") as? [String: Any],
           let items = detail["utterances"] as? [[String: Any]] {
            loadMarks(detail["marks"] as? [[String: Any]])
            lines = items.compactMap { item -> Line? in
                guard let seq = item["seq"] as? Int,
                      let source = item["source"] as? String else { return nil }
                return Line(id: seq, source: source,
                            target: (item["target"] as? String) ?? "",
                            refined: false,
                            latencyMs: (item["latency_ms"] as? Int) ?? 0,
                            at: Date(),
                            startMs: (item["start_ms"] as? Int) ?? 0,
                            endMs: (item["end_ms"] as? Int) ?? 0)
            }
        }
        setPhase(.idle, lines.isEmpty ? "已载入课堂（暂无句子）" : "已载入课堂 · \(lines.count) 句")
    }

    /// 上次课堂 id（用于「保留当前会话」模式）
    static var lastSessionId: String? {
        get { UserDefaults.standard.string(forKey: "aula.lastSessionId") }
        set { UserDefaults.standard.set(newValue, forKey: "aula.lastSessionId") }
    }

    /// 自检用：音频由外部喂（--probe-class-apple），不开麦克风/系统声音
    var externalAudio = false
    func feedExternal(_ samples: [Int16]) { captured(samples) }

    private func beginCapture() {
        if externalAudio { return }
        switch sourceKind {
        case .microphone:
            beginMicrophone()
        case .systemAudio:
            beginSystemAudio()
        }
    }

    private func beginMicrophone() {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            failListening("拿不到麦克风格式：系统里可能没有可用的输入设备。插一个麦克风，或在设置 → 声音 里检查输入源")
            return
        }
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                   sampleRate: 16000, channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: inputFormat, to: target)

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handleTap(buffer, target: target)
        }
        micTapInstalled = true
        watchInputDevice()
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            micTapInstalled = false
            failListening("启动音频引擎失败：\(error.localizedDescription)。先试「系统声音」这一档，或检查麦克风是否被别的应用独占")
            return
        }
        startedAt = Date()
        startTimer()
        setPhase(.listening, "正在听课（麦克风）· \(sessionTitle)")
    }

    private func feedApple(_ samples: [Int16]) {
        if #available(macOS 26.0, *), useAppleV2 {
            appleSpeechV2.feed(int16: samples)
        } else {
            appleSpeech.feed(int16: samples)
        }
    }

    private func stopApple() {
        appleSpeech.stop()
        if #available(macOS 26.0, *) {
            appleSpeechV2.stop()
        }
    }

    /// Apple 语音引擎：识别在本地流式完成，文本送服务端翻译并入库。
    /// 好处是首字快（框架自带分段，不用等静音），代价是需要语音识别授权与语言包。
    private func beginAppleMode() {
        // 直接 setPhase（它自己会切主线程）。之前再包一层 async，「启动中」比「正在听课」晚到，状态一直卡在启动中
        setPhase(.starting, "正在启动 Apple 语音识别…")
        checkTranslationPacks()
        // 之前每次开始都把 appleSeq 清零，但课堂和屏幕上的句子都还是上一轮的——
        // 新句子和旧句子 id 撞号，译文按 id 写回时写到了旧句子上，新句子永远停在「…▌」，
        // 重复 id 还让列表渲染和自动滚动乱跳。现在：每次开始新课堂就真的开新课堂；
        // 续用当前课堂时，编号接着已有的最大值往后数。
        if settings.newSessionEachStart && !keepSessionOnce { appleSessionId = nil }
        keepSessionOnce = false
        followLatest = true
        draft = nil
        sentenceStreamer.reset()
        bindAppleCallbacks()
        if #available(macOS 26.0, *), useAppleV2 {
            // 上次听到的语言排第一：开头几秒还没判出来时，先按它显示
            var languages = settings.listeningLanguages
            if let last = UserDefaults.standard.string(forKey: "aula.lastSpokenLanguage"),
               let index = languages.firstIndex(where: { $0.id == last }), index > 0 {
                languages.insert(languages.remove(at: index), at: 0)
            }
            spokenLanguage = languages[0]
            autoDetecting = languages.count > 1
            languageLocked = false
            appleSpeechV2.lockWhenConfident = autoDetecting && settings.lockDetectedLanguage
            appleSpeechV2.onLanguageChange = { [weak self] language, pending in
                self?.languageChanged(to: language, pending: pending)
            }
            appleSpeechV2.onLocked = { [weak self] language in
                AppLog.write("language: 认准了是\(language.name)，只听这一种")
                self?.languageLocked = true
                UserDefaults.standard.set(language.id, forKey: "aula.lastSpokenLanguage")
            }
            appleSpeechV2.onUnlocked = { [weak self] in self?.languageLocked = false }
            appleSpeechV2.onStatus = { [weak self] text in self?.engineNotice = text }
            if let failure = appleSpeechV2.start(languages: languages) {
                setPhase(.failed, failure)
                return
            }
            ensureAppleSession()
            if let sid = appleSessionId { beginRecorder(sid: sid) }
            if settings.translationEngine == .apple, !spokenLanguage.isTarget {
                appleTranslator.activate(source: spokenLanguage.translationCode, target: "zh-Hans")
            }
            startedAt = Date()
            startTimer()
            setPhase(.listening, "正在听课（Apple 语音 · 新引擎）· \(sessionTitle)")
            beginCapture()
            return
        }
        appleSpeech.onPartial = { [weak self] text in
            guard let self else { return }
            self.noteSentenceStart()
            self.draft = Line(id: self.draftKey, source: text, target: "",
                              refined: false, latencyMs: 0, at: Date(), streaming: true)
        }
        appleSpeech.onFinal = { [weak self] text in
            self?.draft = nil
            self?.commitAppleLine(text)
        }
        appleSpeech.onError = { [weak self] message in
            guard let self, self.phase == .listening || self.phase == .starting else { return }
            self.failListening(message)
        }

        ensureAppleSession()
        if let sid = appleSessionId { beginRecorder(sid: sid) }
        if #available(macOS 15.0, *), settings.translationEngine == .apple {
            appleTranslator.activate(source: "es", target: "zh-Hans")
        }
        if let failure = appleSpeech.start(locale: "es-ES") {
            setPhase(.failed, failure)
            return
        }
        startedAt = Date()
        startTimer()
        setPhase(.listening, "正在听课（Apple 语音）· \(sessionTitle)")
        beginCapture()
    }

    /// V1/V2 共用的回调绑定
    private func bindAppleCallbacks() {
        let partial: (String) -> Void = { [weak self] text in
            guard let self else { return }
            self.noteSentenceStart()
            self.draft = Line(id: self.draftKey, source: text, target: "",
                              refined: false, latencyMs: 0, at: Date(), streaming: true)
        }
        let final: (String) -> Void = { [weak self] text in
            self?.draft = nil
            self?.commitAppleLine(text)
        }
        let failure: (String) -> Void = { [weak self] message in
            guard let self, self.phase == .listening || self.phase == .starting else { return }
            self.failListening(message + "。按 ⌥⌘R 接着听（还是这节课）")
        }
        appleSpeech.onPartial = partial
        appleSpeech.onFinal = final
        appleSpeech.onError = failure
        if #available(macOS 26.0, *) {
            sentenceStreamer.reset()
            appleSpeechV2.onPartial = { [weak self] text in
                guard let self else { return }
                let result = self.sentenceStreamer.update(volatile: text)
                // 定稿时下一句已经冒出几个词：这句其实在那几个词之前就说完了
                // 一次定稿好几句时，每句按"后面还有多少词"往回折，不再全挤在同一时刻
                var after = SentenceStreamer.words(result.tail).count
                    + result.sentences.reduce(0) { $0 + SentenceStreamer.words($1).count }
                for sentence in result.sentences {
                    after -= SentenceStreamer.words(sentence).count
                    self.commitAppleLine(sentence, placeholder: self.draftPlaceholder(for: sentence), tailWords: after)
                }
                self.showDraft(result.tail)
            }
            appleSpeechV2.onFinal = { [weak self] text in
                guard let self else { return }
                let sentences = self.sentenceStreamer.finish(final: text)
                var after = sentences.reduce(0) { $0 + SentenceStreamer.words($1).count }
                for sentence in sentences {
                    after -= SentenceStreamer.words(sentence).count
                    self.commitAppleLine(sentence, placeholder: self.draftPlaceholder(for: sentence), tailWords: after)
                }
                self.resetDraftChunks()
                self.draft = nil
                // final 意味着停顿了：下一句的开始时间等它冒头再记，不能沿用这句的结束时间
                // （否则课间休息后第一句会早 10 分钟）
                self.sentenceStartMs = nil
            }
            appleSpeechV2.onError = failure
        }
    }

    /// 正在说的半句：上屏原文，并**分段追加**翻译。
    ///
    /// 整句反复重翻（哪怕节流）会让译文"一遍一遍从头闪"——用户明确不要。
    /// 现在把半句切成小段：遇到逗号/分号，或攒够 7 个词（留最后 2 个还在变的词不动），
    /// 这一段就冻结并单独翻译，译文**接在后面**。已经显示的译文永远不改；
    /// 整句说完定稿时再换成一次完整的整句译文（每句只换这一次）。
    private func showDraft(_ tail: String) {
        // 识别器偶尔把句末问号单独吐出来，只剩标点的草稿不显示
        guard tail.contains(where: { $0.isLetter || $0.isNumber }) else { draft = nil; return }
        noteSentenceStart()
        var previous = ""
        if let old = draft, Self.sameSentence(old.source, tail) {
            previous = old.target
        } else {
            resetDraftChunks()
        }
        draft = Line(id: draftKey, source: tail, target: previous,
                     refined: false, latencyMs: 0, at: Date(), streaming: true)
        guard settings.translationEngine == .apple, settings.outputMode != .sourceOnly,
              !spokenLanguage.isTarget, !spokenLanguage.isCJK,
              #available(macOS 15.0, *), appleTranslator.supportsDraft else { return }
        let words = SentenceStreamer.words(tail)
        while let end = Self.nextChunkEnd(words, from: chunkFrozenWords) {
            let chunk = words[chunkFrozenWords..<end].joined(separator: " ")
            chunkFrozenWords = end
            translateChunk(chunk)
        }
    }

    /// 下一段冻结到哪个词：最近的子句标点（不能是最后一个词），否则攒够 7 个词时留 2 个不动
    static func nextChunkEnd(_ words: [String], from start: Int) -> Int? {
        guard words.count > start else { return nil }
        let pending = words.count - start
        if pending >= 2 {
            for index in start..<(words.count - 1) {
                if let last = words[index].last, ",;:".contains(last), index + 1 - start >= 2 {
                    return index + 1
                }
            }
        }
        if pending >= 9 { return words.count - 2 }
        return nil
    }

    private func resetDraftChunks() {
        chunkFrozenWords = 0
        chunkGeneration += 1
        chunkResults = [:]
        chunkNextToAppend = 0
        chunkIssued = 0
    }

    private func translateChunk(_ chunk: String) {
        guard #available(macOS 15.0, *) else { return }
        let generation = chunkGeneration
        let index = chunkIssued
        chunkIssued += 1
        appleTranslator.translateChunk(chunk) { [weak self] translated in
            guard let self, generation == self.chunkGeneration else { return }   // 已换句
            self.chunkResults[index] = Self.cleanChunk(translated ?? "")
            // 按顺序接：前一段没回来，后一段先等着
            while let piece = self.chunkResults[self.chunkNextToAppend] {
                self.chunkResults[self.chunkNextToAppend] = nil
                self.chunkNextToAppend += 1
                guard var current = self.draft, !piece.isEmpty else { continue }
                current.target += piece
                AppLog.write("chunk: +「\(piece)」")
                self.draft = current
            }
        }
    }

    /// 片段译文去掉句号（半句还没说完），保留逗号
    static func cleanChunk(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = out.last, "。.!！?？".contains(last) { out.removeLast() }
        return out
    }

    // MARK: - 逐字平滑

    private func kickSmoother() {
        guard draft != nil else {
            smoothTimer?.invalidate()
            smoothTimer = nil
            displayDraft = nil
            return
        }
        guard smoothTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.smoothTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        smoothTimer = timer
    }

    /// 新字到了：按积压量重新定速，约 0.9 秒匀速打完（积压很多时最快 0.5 秒）
    private func retimeSmoother() {
        guard let truth = draft else { return }
        var shownSource = displayDraft?.source ?? ""
        var shownTarget = displayDraft?.target ?? ""
        if !shownSource.isEmpty, !Self.sameSentence(shownSource, truth.source) {
            shownSource = ""
            shownTarget = ""
        }
        let sourceBacklog = Double(max(0, truth.source.count - min(shownSource.count, truth.source.count)))
        let targetBacklog = Double(max(0, truth.target.count - min(shownTarget.count, truth.target.count)))
        sourceSpeed = Self.speed(backlog: sourceBacklog, floor: 12)
        targetSpeed = Self.speed(backlog: targetBacklog, floor: 6)
    }

    static func speed(backlog: Double, floor: Double) -> Double {
        guard backlog > 0 else { return floor }
        let seconds = backlog > 80 ? 0.5 : 0.9
        return max(floor, backlog / seconds)
    }

    private func smoothTick() {
        guard let truth = draft else { kickSmoother(); return }
        var shownSource = displayDraft?.source ?? ""
        var shownTarget = displayDraft?.target ?? ""
        // 换到下一句了：从头逐字打（同一句里的改动才就地替换）
        if !shownSource.isEmpty, !Self.sameSentence(shownSource, truth.source) {
            shownSource = ""
            shownTarget = ""
        }
        sourceCarry += sourceSpeed / 30.0
        targetCarry += targetSpeed / 30.0
        let sourceStep = Int(sourceCarry)
        let targetStep = Int(targetCarry)
        sourceCarry -= Double(sourceStep)
        targetCarry -= Double(targetStep)
        let source = Self.approach(shownSource, truth.source, step: sourceStep)
        let target = Self.approach(shownTarget, truth.target, step: targetStep)
        if source == truth.source { sourceCarry = 0 }
        if target == truth.target { targetCarry = 0 }
        if let current = displayDraft, source == current.source, target == current.target,
           source == truth.source, target == truth.target {
            smoothTimer?.invalidate()       // 已追平，停表；draft 再变会重新启动
            smoothTimer = nil
            return
        }
        if displayDraft?.source != source || displayDraft?.target != target || displayDraft == nil {
            displayDraft = Line(id: draftKey, source: source, target: target,
                                refined: false, latencyMs: 0, at: truth.at, streaming: true)
        }
    }

    /// 从当前显示的文字向目标走 `step` 个字。
    /// 目标改了前面的字（识别器改词）时**就地替换**到当前显示长度，不缩回去重打。
    static func approach(_ shown: String, _ target: String, step: Int) -> String {
        let keep = min(shown.count, target.count)
        return String(target.prefix(keep + max(0, step)))
    }

    /// 两条草稿是不是同一句：前 12 个字符一致
    static func sameSentence(_ a: String, _ b: String) -> Bool {
        let n = min(12, a.count, b.count)
        return n > 0 && a.prefix(n) == b.prefix(n)
    }

    /// 自动识别判出换了语言：清掉旧语言的半句，翻译改用新语言
    /// 老师换语言了但没自动跟上：重新同时听所有候选语言
    func relistenLanguage() {
        guard #available(macOS 26.0, *), languageLocked else { return }
        appleSpeechV2.relisten()
        languageLocked = false
    }

    private func languageChanged(to language: SpokenLanguage, pending: String) {
        AppLog.write("language: 现在是\(language.name)")
        spokenLanguage = language
        UserDefaults.standard.set(language.id, forKey: "aula.lastSpokenLanguage")
        draft = nil
        // 新识别器的草稿里，前面一段可能已经上过屏：对齐后跳过，不重复出句
        let recent = lines.suffix(3).map(\.source).joined(separator: " ")
        sentenceStreamer.prime(shown: recent, in: pending)
        resetDraftChunks()
        if settings.translationEngine == .apple, !language.isTarget, #available(macOS 15.0, *) {
            appleTranslator.activate(source: language.translationCode, target: "zh-Hans")
        }
    }

    /// Apple 识别出的一句：先上屏原文，再异步补译文
    /// 刚说完的这句如果正是草稿那句，先把草稿译文挂上去，等正式译文（约 0.3s）替换——
    /// 不再出现"草稿消失 → 空白「…」→ 译文"的闪一下。
    private func draftPlaceholder(for sentence: String) -> String {
        guard let draft, !draft.target.isEmpty, Self.sameSentence(draft.source, sentence) else { return "" }
        let placeholder = draft.target.trimmingCharacters(in: .whitespaces)
        resetDraftChunks()
        return placeholder
    }

    /// 草稿冒头：识别器出字比开口晚约 1.2 秒，往前倒一点
    private func noteSentenceStart() {
        guard sentenceStartMs == nil else { return }
        sentenceStartMs = max(recorder.offsetMs, recorder.nowMs - 1200)
    }

    /// 每个词约 0.33 秒（西语/英语课堂语速），用来把"已经说出去的尾巴"折回时间
    private static let msPerWord = 330

    private func commitAppleLine(_ text: String, placeholder: String = "", tailWords: Int = 0) {
        guard !text.isEmpty else { return }
        appleSeq += 1
        let seq = appleSeq
        let sid = appleSessionId
        let floor = max(recorder.offsetMs, sentenceStartMs ?? recorder.offsetMs)
        let endMs = max(floor, recorder.nowMs - tailWords * Self.msPerWord)
        let startMs = min(sentenceStartMs ?? max(recorder.offsetMs, endMs - 4000), endMs)
        // 一段草稿里切出好几句时，下一句从这句结束处接着算
        sentenceStartMs = draft == nil ? nil : endMs
        // 讲的就是中文：不用翻译，整句直接作为"译文"那一行显示
        if spokenLanguage.isTarget {
            lines.append(Line(id: seq, source: "", target: text,
                              refined: false, latencyMs: 0, at: Date(), streaming: false,
                              startMs: startMs, endMs: endMs))
            persistLine(seq: seq, source: text, target: text, sid: sid)
            return
        }
        if !placeholder.isEmpty { AppLog.write("commit: #\(seq) 先挂草稿译文「\(String(placeholder.suffix(20)))」") }
        lines.append(Line(id: seq, source: text, target: placeholder,
                          refined: false, latencyMs: 0, at: Date(), streaming: true,
                          startMs: startMs, endMs: endMs))
        if !pendingMarks.isEmpty { applyPendingMarks(to: seq) }

        // 本地翻译：无网络、无额度，延迟最低（AirTranslate 的做法）
        if settings.translationEngine == .apple, #available(macOS 15.0, *) {
            appleTranslator.translate(text) { [weak self] translated in
                guard let self else { return }
                guard let index = self.lines.firstIndex(where: { $0.id == seq }) else { return }
                if let translated, !translated.isEmpty {
                    self.lines[index].target = translated
                    self.lines[index].refined = false
                    self.speech.speak(translated, settings: self.settings)
                    self.lines[index].streaming = false
                    if self.settings.llmRefine, self.serviceReady {
                        self.refineOnServer(seq: seq, text: text, appleTarget: translated, sid: sid)
                    } else {
                        self.persistLine(seq: seq, source: text, target: translated, sid: sid)
                    }
                    return
                }
                // 关键：Apple 翻译失败不能静默——否则就是"有原文没译文"，用户以为坏了。
                // 自动退回服务端翻译，并记日志说明降级了。
                AppLog.write("apple-translate: 这句失败，降级到服务端翻译「\(String(text.prefix(24)))」")
                self.translateOnServer(seq: seq, text: text, sid: sid)
            }
            return
        }

        // 服务端翻译
        translateOnServer(seq: seq, text: text, sid: sid)
    }

    /// 服务端翻译（Apple 本地翻译失败时的降级路径，也是默认路径）
    private func translateOnServer(seq: Int, text: String, sid: String?) {
        guard let sid else {
            if let index = lines.firstIndex(where: { $0.id == seq }) {
                lines[index].streaming = false
            }
            return
        }
        let url = baseURL + "/api/sessions/\(sid)/utterance"
        let payload: [String: Any] = (["source": text, "translate": true] as [String: Any])
            .merging(timing(seq)) { a, _ in a }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Sidecar.post(url, payload: payload, timeout: 40)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let index = self.lines.firstIndex(where: { $0.id == seq }) else { return }
                if let target = result?["target"] as? String, !target.isEmpty {
                    self.lines[index].target = target
                    self.lines[index].refined = true
                    self.speech.speak(target, settings: self.settings)
                } else {
                    AppLog.write("translate: 服务端也没给译文，这句留空（原文已保留）")
                }
                self.lines[index].streaming = false
            }
        }
    }

    /// 大模型精修：Apple 译文已上屏，这里让服务端 LLM（带术语表和上下文）重译一遍，
    /// 回来就替换并标绿点；失败则服务端存 Apple 译文（fallback_target），一句只入库一次。
    private func refineOnServer(seq: Int, text: String, appleTarget: String, sid: String?) {
        guard let sid else { return }
        let url = baseURL + "/api/sessions/\(sid)/utterance"
        let started = Date()
        let payload: [String: Any] = (["source": text, "translate": true, "fallback_target": appleTarget] as [String: Any])
            .merging(timing(seq)) { a, _ in a }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Sidecar.post(url, payload: payload, timeout: 40)
            DispatchQueue.main.async {
                guard let self else { return }
                let refined = (result?["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let elapsed = Date().timeIntervalSince(started)
                guard !refined.isEmpty, refined != appleTarget,
                      let index = self.lines.firstIndex(where: { $0.id == seq }) else {
                    AppLog.write(String(format: "refine: %.2fs 没有更好的译文，保留 Apple 译文", elapsed))
                    return
                }
                self.lines[index].target = refined
                self.lines[index].refined = true
                AppLog.write(String(format: "refine: %.2fs「%@」→「%@」",
                                    elapsed, String(appleTarget.prefix(20)), String(refined.prefix(20))))
            }
        }
    }

    /// 把已翻译的一句写进库（Apple 本地翻译路径用）
    private func persistLine(seq: Int, source: String, target: String, sid: String?) {
        guard let sid else { return }
        let url = baseURL + "/api/sessions/\(sid)/utterance"
        let payload: [String: Any] = (["source": source, "target": target] as [String: Any])
            .merging(timing(seq)) { a, _ in a }
        DispatchQueue.global(qos: .utility).async {
            _ = Sidecar.post(url, payload: payload, timeout: 20)
        }
    }

    /// Apple 模式也需要一节课来落库：纯 HTTP 建，不走 WebSocket
    private func ensureAppleSession() {
        defer { appleSeq = lines.map(\.id).max().map { max($0, 0) } ?? 0 }
        guard appleSessionId == nil else { currentSessionId = appleSessionId; return }
        let title = Self.defaultTitle()
        guard let session = Sidecar.post(baseURL + "/api/sessions", payload: ["title": title]),
              let sid = session["id"] as? String else {
            setPhase(.failed, "建课堂失败：服务端没有响应。看「打开服务日志」")
            return
        }
        appleSessionId = sid
        currentSessionId = sid
        Self.lastSessionId = sid
        sessionTitle = title
        lines = []
        marks = []
    }

    /// 系统声音：ScreenCaptureKit 进程内抓混音。首次会弹屏幕录制授权。
    private func beginSystemAudio() {
        setPhase(.starting, "正在申请屏幕录制权限…")
        // 必须 @MainActor：startTimer 用 Timer.scheduledTimer，挂在没有 RunLoop 的
        // 后台线程上永远不会触发——上一版就是这里导致"计时不动"。
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.systemAudio.start()
                self.startedAt = Date()
                self.startTimer()
                self.setPhase(.listening, "正在听课（系统声音）· \(self.sessionTitle)")
            } catch {
                self.failListening(error.localizedDescription)
            }
        }
    }

    private func handleTap(_ buffer: AVAudioPCMBuffer, target: AVAudioFormat) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard output.frameLength > 0, let channel = output.int16ChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
        // 与系统声音路径同口径的统计：mic 全静音也是常见故障（静音键、选错输入设备）
        micChunks += 1
        micPeak = max(micPeak, chunk.reduce(0) { max($0, abs(Int($1))) })
        if micChunks % 40 == 0 {
            AppLog.write("mic: chunks=\(micChunks) peak=\(micPeak) srcRate=\(Int(buffer.format.sampleRate))")
        }
        captured(chunk)
    }

    func stop() {
        guard phase == .listening || phase == .starting else { return }
        setPhase(.stopping, "正在收尾…")
        flushDraft()
        teardownCapture()
        // flush 让服务端把队列排空，落库不缺最后几句
        realtime.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.realtime.disconnect()
            self.draft = nil
            self.setPhase(.idle, self.lines.isEmpty ? "没有听到内容" : "已结束 · 共 \(self.lines.count) 句")
            self.justFinished = !self.lines.isEmpty
        }
    }

    private func teardownCapture() {
        recorder.finish()
        keepDisplayAwake(false)
        sentenceStartMs = nil
        resetDraftChunks()
        stopApple()
        if #available(macOS 15.0, *) {
            appleTranslator.deactivate()
        }
        timer?.invalidate()
        timer = nil
        if engine.isRunning { engine.stop() }
        if micTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            micTapInstalled = false
        }
        converter = nil
        vad.reset()
        // stopCapture 里可能等最多 3 秒收尾，别放在主线程
        DispatchQueue.global(qos: .userInitiated).async { [systemAudio] in
            systemAudio.stop()
        }
    }

    // MARK: - 事件

    private func wireVad() {
        vad.onSegment = { [weak self] frame in
            self?.segmentCount += 1
            AppLog.write("vad: 定稿段 \(frame.count / 32)ms（累计 \(self?.segmentCount ?? 0)）")
            self?.realtime.send(frame)
        }
        vad.onPartial = { [weak self] frame in
            self?.partialCount += 1
            // 草稿每 0.5-1.2 秒一次，全记会刷屏：只记前 3 次和每 10 次
            let count = self?.partialCount ?? 0
            if count <= 3 || count % 10 == 0 {
                AppLog.write("vad: 草稿段 \(frame.count / 32)ms（累计 \(count)）")
            }
            self?.realtime.send(frame)
        }
        // 系统声音与麦克风走同一个 VAD，切句口径一致
        systemAudio.onSamples = { [weak self] samples in
            self?.captured(samples)
        }
        systemAudio.onFailure = { [weak self] message in
            guard let self, self.phase == .listening || self.phase == .starting else { return }
            AppLog.write("sysaudio: 捕获中断 \(message)")
            DispatchQueue.main.async {
                self.failListening(message + "。按 ⌥⌘R 接着听（还是这节课）")
            }
        }
    }

    /// 拉一次健康信息：语言对与 provider 在开课前就该显示出来。
    /// 同步网络调用，必须离开主线程，否则界面会卡在启动那一秒。
    private func refreshHealth() {
        let url = baseURL + "/api/health"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let health = Sidecar.getAny(url) as? [String: Any] else { return }
            var pair: String?
            var asrLabel: String?
            if let asr = health["asr"] as? [String: Any] {
                let provider = (asr["provider"] as? String) ?? ""
                let model = (asr["model"] as? String) ?? ""
                if !provider.isEmpty {
                    asrLabel = model.isEmpty ? provider : "\(provider)/\(model)"
                }
            }
            if let translate = health["translate"] as? [String: Any] {
                let src = Self.languageName(translate["source_lang"] as? String)
                let dst = Self.languageName(translate["target_lang"] as? String)
                pair = "\(src) → \(dst)"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if let pair { self.languagePair = pair }
                if let asrLabel { self.healthAsr = asrLabel }
            }
        }
    }

    static func languageName(_ code: String?) -> String {
        switch (code ?? "").lowercased() {
        case "es": return "西班牙语"
        case "zh": return "中文"
        case "en": return "英语"
        case "fr": return "法语"
        case "de": return "德语"
        case "it": return "意大利语"
        case "pt": return "葡萄牙语"
        case "ja": return "日语"
        case "ko": return "韩语"
        case "ru": return "俄语"
        default: return (code ?? "").isEmpty ? "未知语言" : (code ?? "").uppercased()
        }
    }

    /// 引擎诊断：把「到底断在哪一环」直接摆出来，不用翻日志。
    func engineDiagnosis() -> String {
        var rows: [String] = []
        rows.append("识别引擎：\(settings.engineKind.label)")
        rows.append("翻译引擎：\(settings.translationEngine.label)")

        let status = AppleSpeech.authorizationStatus()
        let statusText: String
        switch status {
        case .authorized: statusText = "已授权"
        case .notDetermined: statusText = "未询问（点开始会弹窗）"
        case .denied: statusText = "已拒绝"
        case .restricted: statusText = "受系统限制"
        @unknown default: statusText = "未知"
        }
        rows.append("语音识别授权：\(statusText)（raw \(status.rawValue)）")
        rows.append("识别语言包 es-ES：\(AppleSpeech.availability(locale: "es-ES"))")

        if #available(macOS 15.0, *) {
            rows.append("Apple 翻译：成功 \(appleTranslator.successCount) · 失败 \(appleTranslator.failureCount)")
            if appleTranslator.lastLatency > 0 {
                rows.append(String(format: "最近翻译耗时：%.2f 秒", appleTranslator.lastLatency))
            }
            if !appleTranslator.lastError.isEmpty {
                rows.append("最近翻译错误：\(appleTranslator.lastError)")
            }
        }

        rows.append("已识别句子：\(lines.count) 句")
        if let last = lines.last {
            rows.append("最后一句原文：\(String(last.source.prefix(40)))")
            rows.append("最后一句译文：\(last.target.isEmpty ? "（空）" : String(last.target.prefix(40)))")
        }
        rows.append("服务：\(sidecar.statusText)")
        return rows.joined(separator: "\n")
    }

    // MARK: - 音频诊断

    /// 诊断「系统声音识别不出」：分清是没有数据、数据全静音、还是 VAD 没触发。
    /// 三种情况修法完全不同，不能靠猜。
    /// 用独立的 VAD 实例统计，避免污染正式链路的切句状态。
    func diagnoseSystemAudio(seconds: Double = 6, completion: @escaping (String) -> Void) {
        guard phase == .idle || phase == .failed else {
            completion("正在听课／收尾中，先停止再诊断。")
            return
        }
        let permission = SystemAudioSource.hasPermission()
        AppLog.write("诊断: 开始 \(Int(seconds))s，屏幕录制权限=\(permission ? "有" : "无")")

        let box = StatsBox()
        let probeVad = VadSegmenter()
        probeVad.onSegment = { _ in box.bump(segments: 1) }
        probeVad.onPartial = { _ in box.bump(partials: 1) }
        systemAudio.onSamples = { samples in probeVad.feed(samples: samples) }

        Task {
            do {
                try await systemAudio.start()
            } catch {
                wireVad()
                await MainActor.run { completion("启动失败：\(error.localizedDescription)") }
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(max(1, seconds) * 1_000_000_000))
            systemAudio.stop()
            wireVad()   // 恢复正式接线

            let samples = systemAudio.sampleCount
            let peak = systemAudio.peak
            let chunks = systemAudio.chunkCount
            let stats = box.snapshot()
            var lines: [String] = []
            lines.append("屏幕录制权限：\(permission ? "有" : "无")")
            lines.append("音频格式：\(systemAudio.formatDescription.isEmpty ? "未收到音频" : systemAudio.formatDescription)")
            lines.append(String(format: "样本：%d（≈%.1f 秒）  块数：%d", samples, Double(samples) / 16000, chunks))
            lines.append("峰值：\(peak)")
            lines.append("VAD 触发：\(stats.segments) 段 / \(stats.partials) 次草稿")
            lines.append("")
            if samples == 0 {
                lines.append("→ 一个样本都没收到：多半是屏幕录制权限没生效。")
                lines.append("  批过权限后 macOS 一般要求**退出并重新打开 app** 才真正放行音频。")
            } else if peak == 0 {
                lines.append("→ 有数据但全程静音：这就是「权限已给、音频未放行」的典型症状。")
                lines.append("  到 系统设置 → 隐私与安全性 → 屏幕录制 里把 aula 关掉再打开，然后重启 app。")
            } else if stats.segments == 0 {
                lines.append("→ 有声音但 VAD 没切出句子：可能是音量太低（峰值 \(peak)，低于触发阈值）。")
                lines.append("  把系统音量调大一些再试，或改用「麦克风」。")
            } else {
                lines.append("→ 捕获与断句都正常（\(stats.segments) 段），问题应在转写/翻译环节，看 sidecar 日志。")
            }
            let report = lines.joined(separator: "\n")
            AppLog.write("诊断完成:\n\(report)")
            await MainActor.run { completion(report) }
        }
    }

    private func wireRealtime() {
        realtime.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready(let asr, let model, _):
                AppLog.write("ws: ready asr=\(asr)/\(model)")
                self.asrLabel = "\(asr)/\(model)"
                // 告诉服务端这节课要不要翻译（「只要原文」时整条 LLM 调用都省掉）
                self.realtime.sendText("{\"output_mode\":\"\(self.settings.outputMode.serverValue)\"}")
                self.realtime.sendText("{\"translation_priority\":\"\(self.settings.translationPriority.rawValue)\"}")
                self.realtime.sendText("{\"tone\":\"\(self.settings.toneStyle.rawValue)\"}")
                if let sid = self.sessionId { self.beginRecorder(sid: sid) }
                self.beginCapture()
            case .partial(_, let source, let target):
                if self.partialCount <= 3 {
                    AppLog.write("ws: 收到草稿「\(String(source.prefix(30)))」")
                }
                guard !source.isEmpty else { return }
                // 草稿行固定一个负数 id，逐帧覆盖原位，不追加
                let line = Line(id: self.draftKey, source: source, target: target,
                                refined: false, latencyMs: 0, at: Date())
                self.draft = line
                self.setStatus("正在识别…")
            case .transcript(let seq, let key, let source, let target, let latency, let speaker):
                if self.segmentCount <= 3 {
                    AppLog.write("ws: 收到定稿 seq=\(seq) 延迟=\(latency)ms「\(String(source.prefix(30)))」")
                }
                self.draft = nil
                if let index = self.lines.firstIndex(where: { $0.id == seq }) {
                    self.lines[index].source = source
                    self.lines[index].target = target
                    self.lines[index].speaker = speaker
                } else {
                    // key 就是这段的 start_ms（VAD 已按时间轴起点偏移过）
                    self.lines.append(Line(id: seq, source: source, target: target,
                                           refined: false, latencyMs: latency, at: Date(),
                                           streaming: true, speaker: speaker,
                                           startMs: key, endMs: self.recorder.nowMs))
                }
                self.setStatus("转录中 · \(self.lines.count) 句 · 上句 \(latency)ms")
            case .translationDelta(let seq, let delta):
                // 逐字追加：只有"增加"，没有"替换"——这是消除字幕抖动的关键
                guard !delta.isEmpty,
                      let index = self.lines.firstIndex(where: { $0.id == seq }) else { return }
                self.lines[index].target += delta
                self.lines[index].streaming = true
            case .translation(let seq, let target):
                guard let index = self.lines.firstIndex(where: { $0.id == seq }) else { return }
                // 收尾的完整文本：与本地拼出来的一致就只关掉流式标记，
                // 不一致说明漏接了增量，用完整文本兜底（幂等）
                if !target.isEmpty && target != self.lines[index].target {
                    self.lines[index].target = target
                    self.lines[index].refined = true
                }
                self.lines[index].streaming = false
                // 只朗读定稿译文：读草稿或读增量会把一句话读成几十段碎片
                if !target.isEmpty {
                    self.speech.speak(target, settings: self.settings)
                }
            case .status(let message):
                self.setStatus(message)
            case .error(let message):
                self.setStatus("错误：" + message)
            case .flushed:
                break
            }
        }
        realtime.onDisconnect = { [weak self] reason in
            guard let self, self.phase == .listening else { return }
            self.setPhase(.failed, "实时连接断开：\(reason)。已收到的句子都还在；重新按 ⌥⌘R 即可继续，服务日志里有细节")
            self.teardownCapture()
        }
    }

    // MARK: - 听课记录

    /// 把整节课压成一份带 YAML frontmatter 的 Markdown。
    /// 服务端是「分块抽取 → 全局合成」，一分钟的课也要十几秒，期间必须给可见反馈。
    func makeDigest() {
        guard let sessionId = currentSessionId, !lines.isEmpty, !digestBusy else { return }
        digestBusy = true
        digestError = nil
        digest = nil
        // Sidecar.post 是同步阻塞的，不能占主线程
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = Sidecar.post(self.baseURL + "/api/sessions/\(sessionId)/digest",
                                      payload: [:], timeout: 180)
            DispatchQueue.main.async {
                self.digestBusy = false
                if let markdown = result?["markdown"] as? String, !markdown.isEmpty {
                    self.digest = markdown
                } else {
                    self.digestError = "生成失败：看 sidecar 日志（多半是模型额度或网关没起）"
                }
            }
        }
    }

    // MARK: - 杂项

    /// 仅供 `--render-preview` 与自检用：灌假数据，让界面渲染出有内容的样子。
    /// 正常运行时不会调用——真实数据只能从 WS 事件流里来。
    /// `count` 给性能基准用（灌 500 条看长列表渲染）。
    func loadDemoLines(count: Int = 3, listening: Bool = true) {
        if count == 0 {
            // 空态：用来检查音源选择器与引导文案
            lines = []
            draft = nil
            sessionTitle = ""
            statusText = "未开始"
            asrLabel = ""
            phase = .idle
            elapsed = 0
            return
        }
        let samples: [(String, String, Int)] = [
            ("La instalación eléctrica de la vivienda tiene dos tipos de corriente.",
             "住宅电气装置有两种电流。", 871),
            ("La corriente continua es producida por generadores tales como pilas y baterías.",
             "直流电由电池和蓄电池等发电机产生。", 890),
            ("Antes de manipular el cuadro eléctrico hay que consignar la instalación.",
             "在操作配电板之前，必须对装置执行安全隔离挂牌（consignación）。", 886),
        ]
        lines = (0..<max(0, count)).map { index in
            let item = samples[index % samples.count]
            return Line(id: index + 1, source: item.0, target: item.1,
                        refined: index % 3 == 2, latencyMs: item.2, at: Date(),
                        streaming: listening && index == count - 1)
        }
        // 已结束就没有草稿行了——真实停止时 draft 也会被清空
        draft = listening ? Line(id: -1,
                                 source: "El diferencial protege a las personas contra las corrientes de fuga",
                                 target: "差动开关保护人员免受泄漏电流的伤害",
                                 refined: false, latencyMs: 0, at: Date()) : nil
        sessionTitle = "10月23日 12:30 课堂"
        asrLabel = "whisper/small"
        if listening {
            statusText = "转录中 · \(count) 句 · 上句 886ms"
            phase = .listening
            elapsed = 754
        } else {
            // 已结束状态：footer 里要出现「生成听课记录」
            statusText = "已结束 · 共 \(count) 句"
            phase = .idle
            elapsed = 2680
        }
        sessionId = "demo-session-for-preview"
    }

    private func setPhase(_ new: Phase, _ text: String) {
        DispatchQueue.main.async {
            self.phase = new
            self.statusText = text
            // 失败原因单独存一份：状态文案可能被后续事件覆盖，界面上的引导语要留着
            if new == .failed { self.lastError = text }
            if new == .listening { self.keepDisplayAwake(true); self.justFinished = false }
            if new != .listening {
                self.timer?.invalidate()
                self.timer = nil
            }
        }
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusText = text }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let startedAt = self.startedAt else { return }
            self.elapsed = Date().timeIntervalSince(startedAt)
        }
    }

    var elapsedLabel: String {
        let total = Int(elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func defaultTitle() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm 课堂"
        return f.string(from: Date())
    }
}

/// 跨线程计数（音频线程写、主线程读）
final class StatsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var segments = 0
    private var partials = 0

    func bump(segments: Int = 0, partials: Int = 0) {
        lock.lock()
        self.segments += segments
        self.partials += partials
        lock.unlock()
    }

    func snapshot() -> (segments: Int, partials: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (segments, partials)
    }
}
