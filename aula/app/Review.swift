import SwiftUI
import AppKit
import AVFoundation
import Combine

// MARK: - 录音回放

/// 一节课的录音播放器。一节课可能分几段录（继续上次课堂），对外只有一条时间轴：
/// play(atMs:) 自己找是哪一段、从段内第几秒开始，播完一段自动接下一段。
final class ClassPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {

    struct Segment {
        let url: URL
        let offsetMs: Int
        var durationMs: Int
    }

    @Published private(set) var available = false
    @Published private(set) var playing = false
    @Published private(set) var currentMs = 0
    @Published private(set) var totalMs = 0
    @Published var rate: Float = 1 {
        didSet { player?.rate = rate }
    }

    private var segments: [Segment] = []
    private(set) var segmentSignature = ""

    static func signature(_ items: [[String: Any]]) -> String {
        items.map { "\($0["id"] ?? "")/\($0["duration_ms"] ?? "")/\($0["exists"] ?? "")" }.joined(separator: ",")
    }
    private var index = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ items: [[String: Any]]) {
        stop()
        segmentSignature = Self.signature(items)
        segments = items.compactMap { item -> Segment? in
            guard item["exists"] as? Bool ?? true,
                  let path = item["path"] as? String,
                  FileManager.default.fileExists(atPath: path) else { return nil }
            let url = URL(fileURLWithPath: path)
            var duration = item["duration_ms"] as? Int ?? 0
            // 没正常收尾的段（app 中途退出）服务端不知道时长：读文件本身
            if duration <= 0, let probe = try? AVAudioPlayer(contentsOf: url) {
                duration = Int(probe.duration * 1000)
            }
            guard duration > 0 else { return nil }
            return Segment(url: url, offsetMs: item["offset_ms"] as? Int ?? 0, durationMs: duration)
        }
        .sorted { $0.offsetMs < $1.offsetMs }
        available = !segments.isEmpty
        totalMs = segments.last.map { $0.offsetMs + $0.durationMs } ?? 0
        currentMs = segments.first?.offsetMs ?? 0
    }

    /// 从时间轴某处开始播。落在两段之间的空隙（没录音的那几分钟）就从下一段开头播。
    func play(atMs target: Int) {
        guard !segments.isEmpty else { return }
        let ms = max(0, target)
        let found = segments.lastIndex { $0.offsetMs <= ms } ?? 0
        var start = ms - segments[found].offsetMs
        var chosen = found
        if start >= segments[found].durationMs {
            guard found + 1 < segments.count else { return }
            chosen = found + 1
            start = 0
        }
        open(chosen, atMs: start)
        player?.play()
        playing = player?.isPlaying ?? false
        startTimer()
    }

    func toggle() {
        guard available else { return }
        if playing {
            player?.pause()
            playing = false
            timer?.invalidate()
        } else if player != nil {
            player?.play()
            playing = true
            startTimer()
        } else {
            play(atMs: currentMs)
        }
    }

    /// 前进/后退：暂停时保持暂停（之前 play 先把 playing 置真，判断永远失效，一按就开始放）
    func skip(seconds: Double) {
        seek(toMs: min(max(0, currentMs + Int(seconds * 1000)), max(0, totalMs - 500)))
    }

    /// 关窗口、开始上课时：停下但保留位置
    func pausePlayback() {
        guard playing else { return }
        player?.pause()
        playing = false
        timer?.invalidate()
    }

    /// 拖进度条：只挪位置，不改变播放/暂停状态
    func seek(toMs ms: Int) {
        let wasPlaying = playing
        play(atMs: ms)
        if !wasPlaying {
            player?.pause()
            playing = false
            timer?.invalidate()
            currentMs = ms
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playing = false
        timer?.invalidate()
        timer = nil
    }

    private func open(_ segmentIndex: Int, atMs ms: Int) {
        if segmentIndex != index || player == nil {
            player?.stop()
            player = try? AVAudioPlayer(contentsOf: segments[segmentIndex].url)
            player?.delegate = self
            player?.enableRate = true
            player?.prepareToPlay()
            index = segmentIndex
        }
        player?.rate = rate
        player?.currentTime = Double(ms) / 1000
        currentMs = segments[segmentIndex].offsetMs + ms
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let player = self.player, self.index < self.segments.count else { return }
            self.currentMs = self.segments[self.index].offsetMs + Int(player.currentTime * 1000)
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            if self.index + 1 < self.segments.count {
                self.open(self.index + 1, atMs: 0)
                self.player?.play()
            } else {
                self.playing = false
                self.timer?.invalidate()
            }
        }
    }
}

// MARK: - 分析结果（服务端 analysis.py 的 JSON）

struct AnalysisDoc {
    struct Chapter: Identifiable { let id: Int; let title, summary: String; let startSeq, endSeq, startMs: Int }
    struct Point: Identifiable { let id: Int; let point, detail, level: String; let refs: [Int] }
    struct Exam: Identifiable { let id: Int; let point, form, answer, evidence, evidenceLabel: String; let refs: [Int] }
    struct Difficulty: Identifiable { let id: Int; let point, why, explain, example: String; let refs: [Int] }
    struct Confusion: Identifiable { let id: Int; let seq: Int; let teacherSaid, explain: String; let answered: Bool }
    struct Memory: Identifiable { let id: Int; let item, content, tip: String; let refs: [Int] }
    struct Term: Identifiable { let id: Int; let term, translation, note: String }
    struct Card: Identifiable { let id: Int; let q, a: String; let refs: [Int] }
    struct Quiz: Identifiable { let id: Int; let question, type, answer: String; let refs: [Int] }
    struct Task: Identifiable { let id: Int; let text, due: String; let refs: [Int] }

    var title = "", overview = "", signals = "", createdAt = "", model = ""
    var chapters: [Chapter] = []
    var keyPoints: [Point] = []
    var exams: [Exam] = []
    var difficulties: [Difficulty] = []
    var confusions: [Confusion] = []
    var memories: [Memory] = []
    var terms: [Term] = []
    var cards: [Card] = []
    var quizzes: [Quiz] = []
    var tasks: [Task] = []
    var repeated: [(term: String, count: Int)] = []
    var teacherExamCues = 0
    var teacherEmphasisCues = 0

    init() {}

    init(record: [String: Any]) {
        let c = record["content"] as? [String: Any] ?? [:]
        createdAt = (record["created_at"] as? String ?? "").replacingOccurrences(of: "T", with: " ")
        model = record["model"] as? String ?? ""
        title = c["title"] as? String ?? ""
        overview = c["overview"] as? String ?? ""
        signals = (c["meta"] as? [String: Any])?["signals"] as? String ?? ""
        func list(_ key: String) -> [[String: Any]] { c[key] as? [[String: Any]] ?? [] }
        func s(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
        func refs(_ d: [String: Any]) -> [Int] { d["refs"] as? [Int] ?? [] }
        chapters = list("outline").enumerated().map { i, d in
            Chapter(id: i, title: s(d, "title"), summary: s(d, "summary"),
                    startSeq: d["start_seq"] as? Int ?? 0, endSeq: d["end_seq"] as? Int ?? 0,
                    startMs: d["start_ms"] as? Int ?? 0)
        }
        keyPoints = list("key_points").enumerated().map { i, d in
            Point(id: i, point: s(d, "point"), detail: s(d, "detail"), level: s(d, "level"), refs: refs(d))
        }
        exams = list("exam_points").enumerated().map { i, d in
            Exam(id: i, point: s(d, "point"), form: s(d, "form"), answer: s(d, "answer"),
                 evidence: s(d, "evidence"), evidenceLabel: s(d, "evidence_label"), refs: refs(d))
        }
        difficulties = list("difficulties").enumerated().map { i, d in
            Difficulty(id: i, point: s(d, "point"), why: s(d, "why"), explain: s(d, "explain"),
                       example: s(d, "example"), refs: refs(d))
        }
        confusions = list("confusions").enumerated().map { i, d in
            Confusion(id: i, seq: d["seq"] as? Int ?? 0, teacherSaid: s(d, "teacher_said"),
                      explain: s(d, "explain"), answered: d["answered"] as? Bool ?? true)
        }
        memories = list("memory_points").enumerated().map { i, d in
            Memory(id: i, item: s(d, "item"), content: s(d, "content"), tip: s(d, "tip"), refs: refs(d))
        }
        terms = list("terms").enumerated().map { i, d in
            Term(id: i, term: s(d, "term"), translation: s(d, "translation"), note: s(d, "note"))
        }
        cards = list("flashcards").enumerated().map { i, d in
            Card(id: i, q: s(d, "q"), a: s(d, "a"), refs: refs(d))
        }
        quizzes = list("self_test").enumerated().map { i, d in
            Quiz(id: i, question: s(d, "question"), type: s(d, "type"), answer: s(d, "answer"), refs: refs(d))
        }
        tasks = list("assignments").enumerated().map { i, d in
            Task(id: i, text: s(d, "text"), due: s(d, "due"), refs: refs(d))
        }
        repeated = list("repeated_terms").map { ($0["term"] as? String ?? "", $0["count"] as? Int ?? 0) }
        for cue in list("teacher_cues") {
            let tags = cue["tags"] as? [String] ?? []
            if tags.contains("exam") { teacherExamCues += 1 }
            if tags.contains("emphasis") { teacherEmphasisCues += 1 }
        }
    }
}

// MARK: - 复习状态

/// 转录库右侧：一节课的复习界面（转写 + 回放 / AI 分析 / 笔记）。
final class ReviewStore: ObservableObject {

    enum Tab: String, CaseIterable, Identifiable {
        case transcript, analysis, notes
        var id: String { rawValue }
        var label: String {
            switch self {
            case .transcript: return "转写"
            case .analysis: return "AI 分析"
            case .notes: return "笔记"
            }
        }
    }

    enum AnalysisState: Equatable {
        case none, running(String), done, failed(String)
    }

    struct Line: Identifiable {
        let id: Int
        let source: String
        let target: String
        let startMs: Int
    }

    @Published var tab: Tab = .transcript
    @Published private(set) var sessionId: String?
    @Published private(set) var lines: [Line] = []
    @Published private(set) var marks: [ClassMark] = []
    @Published private(set) var loading = false
    @Published private(set) var analysis = AnalysisDoc()
    @Published private(set) var analysisState: AnalysisState = .none
    @Published private(set) var stale = false
    @Published var flipped: Set<Int> = []
    @Published var revealed: Set<Int> = []
    @Published var focusSeq: Int?
    @Published private(set) var playingSeq: Int?
    @Published var hoveredSeq: Int?
    @Published var followPlayback = true
    @Published var noteDraft = ""

    let player = ClassPlayer()
    private let baseURL: () -> String
    private var pollTimer: Timer?
    private var bag: Set<AnyCancellable> = []
    private var tempId = -1

    init(baseURL: @escaping () -> String) {
        self.baseURL = baseURL
        // 播放位置一变，就算出正在播哪句（高亮 + 跟随滚动）
        player.$currentMs
            .removeDuplicates()
            .sink { [weak self] ms in self?.updatePlaying(ms) }
            .store(in: &bag)
    }

    var hasAudio: Bool { player.available }
    /// 老课堂（加时间轴之前录的）每句 start_ms 都是 0：显示句号，不显示一排 00:00
    var hasTiming: Bool { lines.contains { $0.startMs > 0 } }

    func load(_ id: String?) {
        guard let id else {
            sessionId = nil
            lines = []
            marks = []
            player.load([])
            return
        }
        let changed = id != sessionId
        if changed {
            sessionId = id
            flipped = []
            revealed = []
            playingSeq = nil
            focusSeq = nil
            hoveredSeq = nil
            noteDraft = ""
            analysis = AnalysisDoc()
            analysisState = .none
            player.load([])
        }
        loading = true
        let url = baseURL() + "/api/sessions/\(id)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let detail = Sidecar.getAny(url) as? [String: Any] ?? [:]
            let lines = (detail["utterances"] as? [[String: Any]] ?? []).compactMap { item -> Line? in
                guard let seq = item["seq"] as? Int else { return nil }
                return Line(id: seq, source: item["source"] as? String ?? "",
                            target: item["target"] as? String ?? "", startMs: item["start_ms"] as? Int ?? 0)
            }
            let marks = (detail["marks"] as? [[String: Any]] ?? []).compactMap(ClassMark.init(json:))
            let recordings = detail["recordings"] as? [[String: Any]] ?? []
            DispatchQueue.main.async {
                guard let self, self.sessionId == id else { return }
                self.lines = lines
                self.marks = marks
                // 同一节课重新载入（比如从菜单栏回到转录库）不要把播放位置清零；录音段变了才重装
                if changed || self.player.segmentSignature != ClassPlayer.signature(recordings) {
                    self.player.load(recordings)
                }
                self.loading = false
                self.refreshAnalysis()
            }
        }
    }

    // MARK: 定位

    /// 点时间 / 点引用：滚到那句；有录音就从那句前一点开始播
    func jump(to seq: Int, play: Bool = true) {
        focusSeq = seq
        // 没有录音（老课堂、关了录音）：点引用就切到转写页看原句，不能点了没反应
        if !hasAudio, tab != .transcript { tab = .transcript }
        guard play, hasAudio, let line = lines.first(where: { $0.id == seq }) else { return }
        player.play(atMs: max(0, line.startMs - 1000))   // 时间是估的，提前 1 秒起播不吞字
    }

    func startMs(of seq: Int) -> Int { lines.first { $0.id == seq }?.startMs ?? 0 }
    func text(of seq: Int) -> String {
        guard let line = lines.first(where: { $0.id == seq }) else { return "" }
        if line.source.isEmpty || line.source == line.target { return line.target }
        return line.target.isEmpty ? line.source : line.source + "\n" + line.target
    }

    private func updatePlaying(_ ms: Int) {
        guard player.playing || playingSeq != nil, !lines.isEmpty else { return }
        // 二分：最后一句 startMs <= ms
        var low = 0, high = lines.count - 1, found = -1
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].startMs <= ms { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let seq = found >= 0 ? lines[found].id : nil
        if seq != playingSeq { playingSeq = seq }
    }

    // MARK: 标记与笔记（课后也能补）

    func kinds(for seq: Int) -> Set<MarkKind> {
        Set(marks.filter { $0.seq == seq && $0.kind != .note }.map(\.kind))
    }

    func toggleMark(_ kind: MarkKind, seq: Int) {
        guard let sid = sessionId else { return }
        if let existing = marks.first(where: { $0.seq == seq && $0.kind == kind }) {
            deleteMark(existing)
            return
        }
        let mark = ClassMark(id: nextTemp(), seq: seq, kind: kind, text: "", atMs: startMs(of: seq))
        withAnimation(Motion.ifAllowed(Motion.snappy)) { marks.append(mark) }
        save(mark, sid: sid)
    }

    /// 课后补笔记：钉在播放位置（在听）或选中的那句
    func addNote() {
        let text = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let sid = sessionId else { return }
        let anchor = noteAnchor
        let mark = ClassMark(id: nextTemp(), seq: anchor.seq, kind: .note, text: text, atMs: anchor.ms)
        withAnimation(Motion.ifAllowed(Motion.arrive)) { marks.append(mark) }
        noteDraft = ""
        save(mark, sid: sid)
    }

    var noteAnchor: (seq: Int?, ms: Int) {
        if hasAudio, player.playing || player.currentMs > 0 {
            return (playingSeq, player.currentMs)
        }
        if let focus = focusSeq { return (focus, startMs(of: focus)) }
        return (lines.last?.id, lines.last?.startMs ?? 0)
    }

    func deleteMark(_ mark: ClassMark) {
        withAnimation(Motion.ifAllowed(Motion.snappy)) { marks.removeAll { $0.id == mark.id } }
        guard let sid = sessionId, mark.id > 0 else { return }
        let url = baseURL() + "/api/sessions/\(sid)/marks/\(mark.id)"
        DispatchQueue.global(qos: .utility).async { _ = Sidecar.deleteAny(url) }
    }

    private func nextTemp() -> Int { tempId -= 1; return tempId }

    private func save(_ mark: ClassMark, sid: String) {
        var payload: [String: Any] = ["kind": mark.kind.rawValue, "text": mark.text, "at_ms": mark.atMs]
        if let seq = mark.seq { payload["seq"] = seq }
        let url = baseURL() + "/api/sessions/\(sid)/marks"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let saved = Sidecar.post(url, payload: payload).flatMap(ClassMark.init(json:))
            DispatchQueue.main.async {
                guard let self, let saved, let index = self.marks.firstIndex(where: { $0.id == mark.id }) else { return }
                self.marks[index].id = saved.id
                if self.analysisState == .done { self.stale = true }
            }
        }
    }

    // MARK: AI 分析

    func startAnalysis() {
        guard let sid = sessionId else { return }
        analysisState = .running("准备中…")
        let url = baseURL() + "/api/sessions/\(sid)/analysis"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Sidecar.post(url, payload: [:], timeout: 15)
            DispatchQueue.main.async {
                guard let self, self.sessionId == sid else { return }
                if let status = result?["status"] as? String, status == "running" {
                    self.startPolling()
                } else {
                    let detail = result?["detail"] as? String ?? "服务没有响应"
                    self.analysisState = .failed(detail)
                }
            }
        }
    }

    private func refreshAnalysis() {
        guard let sid = sessionId else { return }
        let url = baseURL() + "/api/sessions/\(sid)/analysis"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Sidecar.get(url, timeout: 8)
            DispatchQueue.main.async {
                guard let self, self.sessionId == sid else { return }
                self.apply(result)
            }
        }
    }

    private func apply(_ result: [String: Any]?) {
        let status = result?["status"] as? String ?? "none"
        if let record = result?["record"] as? [String: Any] {
            analysis = AnalysisDoc(record: record)
        }
        stale = result?["stale"] as? Bool ?? false
        switch status {
        case "running":
            analysisState = .running(result?["progress"] as? String ?? "分析中…")
            if pollTimer == nil { startPolling() }
        case "done":
            withAnimation(Motion.ifAllowed(Motion.swap)) { analysisState = .done }
            stopPolling()
        case "failed":
            analysisState = .failed(result?["error"] as? String ?? "未知错误")
            stopPolling()
        default:
            analysisState = .none
            stopPolling()
        }
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refreshAnalysis() }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 抽认卡导出成 Anki 能直接导入的 TSV（正面 Tab 背面）
    func exportFlashcards(title: String) {
        guard !analysis.cards.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(title)-抽认卡.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let clean: (String) -> String = { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: "<br>") }
        let body = analysis.cards.map { clean($0.q) + "\t" + clean($0.a) }.joined(separator: "\n") + "\n"
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - 视图

struct SessionReviewView: View {
    @ObservedObject var review: ReviewStore
    @ObservedObject var player: ClassPlayer
    let title: String
    var onExport: () -> Void
    var onResume: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.3)
            Group {
                switch review.tab {
                case .transcript: ReviewTranscript(review: review)
                case .analysis: AnalysisPane(review: review, title: title)
                case .notes: ReviewNotes(review: review, player: player)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            if player.available {
                Divider().opacity(0.3)
                PlayerBar(player: player, review: review)
            }
        }
        .animation(Motion.swap, value: review.tab)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Picker("", selection: $review.tab) {
                ForEach(ReviewStore.Tab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Menu {
                Button("导出 Markdown（含分析与笔记）…") { onExport() }
                Button("导出抽认卡（Anki）…") { review.exportFlashcards(title: title) }
                    .disabled(review.analysis.cards.isEmpty)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("导出")
            Button {
                onResume()
            } label: {
                Text("继续这节课").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(PillButtonStyle(fill: Theme.teal, horizontal: 12, vertical: 5))
            .help("把这节课载回上课界面接着听（双击列表也行）")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
    }

    private var subtitle: String {
        var parts = ["\(review.lines.count) 句"]
        if player.available { parts.append("录音 " + Timecode.label(player.totalMs)) } else if !review.lines.isEmpty {
            parts.append("无录音")
        }
        let flagged = review.marks.filter { $0.kind != .note }.count
        let notes = review.marks.count - flagged
        if flagged > 0 { parts.append("标记 \(flagged)") }
        if notes > 0 { parts.append("笔记 \(notes)") }
        return parts.joined(separator: " · ")
    }
}

/// 时间按钮：点了从这句播
struct TimeButton: View {
    let ms: Int
    var active = false
    var enabled = true
    /// 没有时间轴时显示的替代文字（如「#12」）
    var label: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if enabled {
                    Image(systemName: active ? "speaker.wave.2.fill" : "play.fill")
                        .font(.system(size: 7.5, weight: .bold))
                }
                Text(label ?? Timecode.label(ms)).font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(active ? Color.white : Theme.teal)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(active ? Theme.teal : Theme.teal.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: 转写

struct ReviewTranscript: View {
    @ObservedObject var review: ReviewStore

    var body: some View {
        if review.loading && review.lines.isEmpty {
            ProgressView().controlSize(.small)
        } else if review.lines.isEmpty {
            Text("这节课没有内容").font(.system(size: 12)).foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(review.lines) { line in
                            row(line).id(line.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .onChange(of: review.focusSeq) { seq in
                    guard let seq else { return }
                    withAnimation(Motion.ifAllowed(.easeInOut(duration: 0.3))) { proxy.scrollTo(seq, anchor: .center) }
                }
                .onChange(of: review.playingSeq) { seq in
                    guard let seq, review.followPlayback, review.player.playing else { return }
                    withAnimation(Motion.ifAllowed(.easeInOut(duration: 0.3))) { proxy.scrollTo(seq, anchor: .center) }
                }
                .onAppear {
                    if let seq = review.focusSeq { proxy.scrollTo(seq, anchor: .center) }
                }
            }
        }
    }

    private func row(_ line: ReviewStore.Line) -> some View {
        let flags = review.kinds(for: line.id)
        let notes = review.marks.filter { $0.kind == .note && $0.seq == line.id }
        let playing = review.playingSeq == line.id && review.player.playing
        let focused = review.focusSeq == line.id
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            TimeButton(ms: line.startMs, active: playing, enabled: review.hasAudio,
                       label: review.hasTiming ? nil : "#\(line.id)") {
                review.jump(to: line.id)
            }
            .help(review.hasAudio ? "从这句开始播" : "这节课没有录音")
            .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if !line.source.isEmpty && line.source != line.target {
                    Text(line.source)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                if !line.target.isEmpty {
                    Text(line.target).font(.system(size: 14, weight: .medium))
                }
                ForEach(notes) { note in
                    Label(note.text, systemImage: "pencil")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.teal)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                if review.hoveredSeq == line.id {
                    MarkToggleRow(active: flags) { kind in review.toggleMark(kind, seq: line.id) }
                        .transition(.opacity)
                } else {
                    ForEach(MarkKind.flags.filter { flags.contains($0) }) { MarkBadge(kind: $0, size: 11) }
                }
            }
            .frame(width: 78, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(playing ? Theme.teal.opacity(0.10) : (focused ? Color.primary.opacity(0.05) : .clear))
        )
        .animation(Motion.swap, value: playing)
        .animation(Motion.swap, value: review.hoveredSeq == line.id)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { review.hoveredSeq = line.id } else if review.hoveredSeq == line.id { review.hoveredSeq = nil }
        }
        .contextMenu {
            if review.hasAudio { Button("从这句开始播") { review.jump(to: line.id) } }
            ForEach(MarkKind.flags) { kind in
                Button(flags.contains(kind) ? "取消「\(kind.label)」" : "标为「\(kind.label)」") {
                    review.toggleMark(kind, seq: line.id)
                }
            }
            Divider()
            Button("复制这句") { Clipboard.copy(review.text(of: line.id)) }
        }
    }
}

// MARK: 播放条

struct PlayerBar: View {
    @ObservedObject var player: ClassPlayer
    @ObservedObject var review: ReviewStore

    private static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        HStack(spacing: 12) {
            Button { player.skip(seconds: -10) } label: { Image(systemName: "gobackward.10") }
                .buttonStyle(.plain)
                .help("后退 10 秒")
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 30, height: 30)
                    .foregroundStyle(.white)
                    .background(Circle().fill(Theme.teal))
                    .symbolSwap()
            }
            .buttonStyle(.plain)
            .help(player.playing ? "暂停" : "播放")
            .background { spaceShortcut }
            Button { player.skip(seconds: 10) } label: { Image(systemName: "goforward.10") }
                .buttonStyle(.plain)
                .help("前进 10 秒")
            Text(Timecode.label(player.currentMs))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
            Slider(value: Binding(get: { Double(player.currentMs) },
                                  set: { player.seek(toMs: Int($0)) }),
                   in: 0...Double(max(1, player.totalMs)))
                .controlSize(.small)
            Text(Timecode.label(player.totalMs))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            Menu {
                ForEach(Self.rates, id: \.self) { rate in
                    Button((rate == player.rate ? "✓ " : "") + Self.rateLabel(rate)) { player.rate = rate }
                }
            } label: {
                Text(Self.rateLabel(player.rate))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("播放速度：外语听不清可以放慢到 0.75×")
            Toggle(isOn: $review.followPlayback) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help("播放时转写跟着滚动")
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(.bar)
    }

    /// 空格播放/暂停：在笔记页（有输入框）不抢空格
    @ViewBuilder
    private var spaceShortcut: some View {
        if review.tab != .notes {
            Button("") { player.toggle() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
                .allowsHitTesting(false)
        }
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == 1 ? "1×" : String(format: "%g×", rate)
    }
}

// MARK: 笔记

struct ReviewNotes: View {
    @ObservedObject var review: ReviewStore
    @ObservedObject var player: ClassPlayer

    var body: some View {
        VStack(spacing: 0) {
            if review.marks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "note.text").font(.system(size: 26, weight: .light))
                        .foregroundStyle(Theme.teal.opacity(0.6))
                    Text("这节课还没有笔记和标记").font(.system(size: 13, weight: .medium))
                    Text("上课时按 ⌘1 / ⌘2 / ⌘3 标重点、没懂、考点，或在笔记栏随手记。\n课后也可以在「转写」里悬停一句补标，或在下面补一条笔记。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(review.marks.sorted { ($0.atMs, $0.id) < ($1.atMs, $1.id) }) { mark in
                            row(mark)
                        }
                    }
                    .padding(16)
                }
            }
            Divider().opacity(0.3)
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("补一条笔记，回车保存", text: $review.noteDraft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .lineLimit(1...5)
                        .onSubmit { review.addNote() }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10)))
                    Text("会钉在 \(Timecode.label(review.noteAnchor.ms))"
                         + (review.noteAnchor.seq.map { "（第 \($0) 句）" } ?? "")
                         + (player.available ? " · 播放到哪就钉在哪" : ""))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
        }
    }

    private func row(_ mark: ClassMark) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            TimeButton(ms: mark.atMs, enabled: review.hasAudio) {
                if let seq = mark.seq { review.jump(to: seq) } else { review.player.play(atMs: mark.atMs) }
            }
            .frame(width: 70, alignment: .leading)
            Image(systemName: mark.kind.icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(mark.kind.color)
            VStack(alignment: .leading, spacing: 3) {
                if mark.kind == .note {
                    Text(mark.text).font(.system(size: 13))
                } else {
                    Text(mark.kind.label).font(.system(size: 12, weight: .medium)).foregroundStyle(mark.kind.color)
                }
                if let seq = mark.seq {
                    Text(review.text(of: seq))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.035)))
        .contextMenu {
            if let seq = mark.seq {
                Button("在转写里查看") {
                    review.tab = .transcript
                    review.jump(to: seq, play: false)
                }
            }
            if mark.kind == .note { Button("复制") { Clipboard.copy(mark.text) } }
            Button("删除", role: .destructive) { review.deleteMark(mark) }
        }
    }
}
