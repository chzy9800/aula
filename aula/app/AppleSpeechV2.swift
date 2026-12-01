import Foundation
import Speech
import NaturalLanguage
import AVFoundation

/// Apple 语音识别（macOS 26+ 的 `SpeechAnalyzer` + `SpeechTranscriber`）。
///
/// 这是 AirTranslate 用的同一套 API，也是"边说边出字"的真正来源：
/// 框架自己分段、自己出 volatile 结果，不需要我们做 VAD 切句。
///
/// 踩过的两个关键坑（都表现为"静默无输出"，不报错）：
///  1. 音频格式必须是 `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:)`
///     返回的那个（实测是 16kHz / 1ch / **Float32 / interleaved = true**）。
///     给 Int16 或非交错格式，`continuation.yield` 会直接阻塞。
///  2. 投喂完不能立刻 `finalizeAndFinishThroughEndOfInput`，框架还在处理缓冲，
///     要给它一点时间，否则尾部内容丢失。
///
///  3. （2026-11 实测）`reportingOptions` 只给 `.volatileResults` 时，草稿要攒 ~11 秒音频才出第一条——
///     根本不是"边说边出"。必须加 `.fastResults`：首字 ~1s，之后每秒更新。
///  4. 用之前要 `AssetInventory.reserve(locale:)` 并确认模型已装好；模型没装时会静默退化。
///  5. 它不需要 SFSpeechRecognizer 的语音识别授权（未授权的命令行进程实测可用），
///     所以不再拿授权状态挡路——之前就卡在这里过。
///
/// 准确率：对真人/清晰讲课音频很好（实测整段西语一字不差）；对老的 Eddy 合成音差，
/// 那是测试样本的问题，不是引擎问题。
@available(macOS 26.0, *)
final class AppleSpeechV2 {

    enum Availability {
        case ready
        case unsupported
        case unauthorized
    }

    private var transcribers: [SpeechTranscriber] = []
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var consumers: [Task<Void, Never>] = []

    /// 自动识别语言：每种候选语言一个识别器，同一段音频同时送给它们
    private(set) var languages: [SpokenLanguage] = []
    /// 当前判定的语言（下标），只有它的结果上屏
    private(set) var active = 0
    /// 每种语言识别器最近的文字（已定稿尾巴 + 当前草稿），用来判断"这是不是我这种语言"
    private var history: [String] = []
    private var segment: [String] = []
    /// 没上屏的识别器最近说完的句子（10 秒内）：切换到它时补上，不然切换前那一句会丢
    private var unshown: [[(at: Date, text: String)]] = []
    private var lastJudgeAt = Date.distantPast
    private var pendingSwitch: (index: Int, votes: Int)?
    /// 语言切换了：新语言 + 新识别器手上已有的草稿（其中前半段可能已经由旧识别器上过屏）
    var onLanguageChange: ((SpokenLanguage, String) -> Void)?
    /// 认出语言后只留这一种识别器、其它关掉（省电、不会再误切）。要再判断就调 `relisten()`
    var lockWhenConfident = false
    private(set) var locked = false
    private var confidentVotes = 0
    var onLocked: ((SpokenLanguage) -> Void)?
    /// 锁定后发现讲的换了语言，自己解锁了
    var onUnlocked: (() -> Void)?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var lastPartial = ""

    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// 课程术语（可选）：喂给识别器做上下文，专业词更容易认对
    var contextualStrings: [String]?

    /// 预约语言 + 确认模型已装（没装就下载，Apple 官方语音模型，和 AirTranslate 首次用时一样）
    static func prepareAssets(locale: Locale, transcriber: SpeechTranscriber,
                              status: ((String?) -> Void)? = nil) async {
        do {
            let reserved = try await AssetInventory.reserve(locale: locale)
            AppLog.write("speech-v2: 预约语言 \(locale.identifier) → \(reserved)")
        } catch {
            AppLog.write("speech-v2: 预约语言失败 \(error.localizedDescription)")
        }
        let before = await AssetInventory.status(forModules: [transcriber])
        AppLog.write("speech-v2: 模型状态 \(before)")
        guard before != .installed else { return }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                AppLog.write("speech-v2: 正在下载语音模型…")
                let name = SpokenLanguage.find(locale.identifier.replacingOccurrences(of: "_", with: "-"))?.name ?? locale.identifier
                status?("第一次用要下载\(name)语音模型（几分钟，要联网）。声音先存着，下载完马上补出字幕")
                try await request.downloadAndInstall()
                status?(nil)
            }
            AppLog.write("speech-v2: 模型状态 \(await AssetInventory.status(forModules: [transcriber]))")
        } catch {
            AppLog.write("speech-v2: 模型下载失败 \(error.localizedDescription)")
            status?("语音模型下载失败：\(error.localizedDescription)。检查网络后停止再开始")
        }
    }

    static func authorizationStatus() -> SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    /// 只判授权：语言是否支持交给框架在 start 时报错
    /// （`supportedLocales` 是 async，没法在同步方法里查）
    static func availability(locale: String) -> Availability {
        SFSpeechRecognizer.authorizationStatus() == .authorized ? .ready : .unauthorized
    }

    // MARK: - 生命周期

    /// 兼容旧调用：只听一种语言
    func start(locale: String) -> String? {
        start(languages: [SpokenLanguage.find(locale) ?? SpokenLanguage.spanish])
    }

    /// 同时听几种语言；`languages[0]` 是一开始假定的语言。
    func start(languages: [SpokenLanguage]) -> String? {
        AppLog.write("speech-v2: 授权状态 \(SFSpeechRecognizer.authorizationStatus().rawValue)（新引擎不依赖它）"
                     + " · 候选语言 \(languages.map(\.name).joined(separator: "/"))")
        guard !languages.isEmpty else { return "没有可用的识别语言" }
        lastPartial = ""
        self.languages = languages
        active = 0
        history = Array(repeating: "", count: languages.count)
        segment = Array(repeating: "", count: languages.count)
        unshown = Array(repeating: [], count: languages.count)
        pendingSwitch = nil
        locked = false
        confidentVotes = 0

        let transcribers = languages.map(Self.makeTranscriber)
        self.transcribers = transcribers
        let analyzer = SpeechAnalyzer(modules: transcribers)
        self.analyzer = analyzer

        // 每种语言一个结果消费者
        consumers = transcribers.enumerated().map { index, transcriber in consume(index: index, transcriber) }

        // 异步启动：targetFormat 要 await 拿，start(inputSequence:) 也是 async
        Task { [weak self] in
            guard let self, let analyzer = self.analyzer else { return }
            for (language, transcriber) in zip(languages, transcribers) {
                await Self.prepareAssets(
                    locale: Locale(identifier: language.id.replacingOccurrences(of: "-", with: "_")),
                    transcriber: transcriber,
                    status: { text in DispatchQueue.main.async { self.onStatus?(text) } })
            }
            if let contextual = self.contextualStrings, !contextual.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = contextual
                try? await analyzer.setContext(context)
            }
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: transcribers)
                ?? AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                 sampleRate: 16000, channels: 1, interleaved: true)!
            await MainActor.run { self.targetFormat = format }
            AppLog.write("speech-v2: 输入格式 \(format)")

            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            await MainActor.run {
                self.continuation = continuation
                self.flushPending()
            }
            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                await MainActor.run { self.onError?("启动识别器失败：\(error.localizedDescription)") }
            }
        }
        return nil
    }

    private static func makeTranscriber(_ language: SpokenLanguage) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: Locale(identifier: language.id.replacingOccurrences(of: "-", with: "_")),
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
    }

    private func consume(index: Int, _ transcriber: SpeechTranscriber) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    guard !text.isEmpty else { continue }
                    await MainActor.run { self?.receive(index: index, text: text, isFinal: result.isFinal) }
                }
            } catch is CancellationError {
            } catch {
                await MainActor.run {
                    guard let self, !self.locked || index == self.active else { return }
                    self.onError?("识别流中断：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - 锁定 / 重新识别

    /// 只留当前语言的识别器：其它的从分析器里摘掉，不再耗电
    private func lock() {
        guard let analyzer, !locked, languages.count > 1 else { return }
        locked = true
        pendingSwitch = nil
        voicedWithoutText = 0
        let keep = transcribers[active]
        for index in consumers.indices where index != active { consumers[index].cancel() }
        AppLog.write("speech-v2: 认准了是\(languages[active].name)，只留这一种识别器")
        Task {
            do { try await analyzer.setModules([keep]) }
            catch { AppLog.write("speech-v2: 关掉其它识别器失败 \(error.localizedDescription)") }
        }
        onLocked?(languages[active])
    }

    /// 重新同时听所有候选语言（老师换语言了，或者认错了）
    func relisten() {
        guard let analyzer, locked else { return }
        locked = false
        confidentVotes = 0
        driftVotes = 0
        voicedWithoutText = 0
        pendingSwitch = nil
        for index in languages.indices where index != active {
            transcribers[index] = Self.makeTranscriber(languages[index])
            consumers[index] = consume(index: index, transcribers[index])
            history[index] = ""
            segment[index] = ""
            unshown[index] = []
        }
        let all = transcribers
        AppLog.write("speech-v2: 重新识别语言，同时听 \(languages.map(\.name).joined(separator: "/"))")
        Task {
            do { try await analyzer.setModules(all) }
            catch { AppLog.write("speech-v2: 恢复识别器失败 \(error.localizedDescription)") }
        }
    }

    // MARK: - 结果与语言判定

    private func receive(index: Int, text: String, isFinal: Bool) {
        guard index < segment.count, !locked || index == active else { return }
        if isFinal {
            history[index] = String((history[index] + " " + text).suffix(160))
            segment[index] = ""
            if index != active {
                unshown[index].append((Date(), text))
                unshown[index].removeAll { Date().timeIntervalSince($0.at) > 10 }
            }
        } else {
            segment[index] = text
        }
        if index == active, text != lastActiveText {
            lastActiveText = text
            if text.contains(where: { $0.isLetter }) { voicedWithoutText = 0 }
        }
        if index == active {
            if isFinal {
                AppLog.write("speech-v2: 定稿[\(languages[index].name)]「\(String(text.prefix(40)))」")
                lastPartial = ""
                onFinal?(text)
            } else if text != lastPartial {
                lastPartial = text
                onPartial?(text)
            }
        }
        judgeLanguage()
    }

    /// 谁的文字最像它自己那种语言，就是在说哪种语言。
    ///
    /// 实测：听错语言的识别器会吐出四不像（西语识别器听英语 → 判出来是英语，不是西语；
    /// 英语识别器听西语 → 判成葡语/荷兰语），而对的那个第 1 秒就 0.99。
    /// 草稿阶段没有置信度可用，所以只看文字。切换要连续两次判定、且旧语言明显不像，避免来回跳。
    private func judgeLanguage() {
        guard languages.count > 1, Date().timeIntervalSince(lastJudgeAt) > 0.4 else { return }
        lastJudgeAt = Date()
        if locked { watchLockedLanguage(); return }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = languages.map(\.nl)
        var scores: [Double?] = []
        var sampleLetters: [Int] = []
        for (index, language) in languages.enumerated() {
            // 只看最近约 70 个字符；当前这段够长时只看当前这段，不带历史。
            // 历史里是这个识别器之前听别的语言时吐出的字，混进来会让切换慢好几秒（实测 5–8 秒）
            let current = segment[index]
            // 当前这段一个字都没有：这个识别器没听出东西（比如西语识别器听中文），
            // 不能拿它以前的历史来算分——历史全是西语，会让西语一直"赢"、永远不切换
            //（只剩标点也算没听出东西：实测西语识别器听中文时草稿只有一个 "."）
            sampleLetters.append(0)
            guard current.contains(where: { $0.isLetter }) else { scores.append(nil); continue }
            let source = current.filter { $0.isLetter }.count >= (language.isCJK ? 6 : 15)
                ? current : history[index] + " " + current
            let sample = String(source.suffix(70))
            let letters = sample.filter { $0.isLetter }.count
            sampleLetters[index] = letters
            guard letters >= (language.isCJK ? 4 : 10) else { scores.append(nil); continue }
            recognizer.reset()
            recognizer.processString(sample)
            let hypotheses = recognizer.languageHypotheses(withMaximum: languages.count)
            scores.append(hypotheses[language.nl] ?? 0)
        }
        if ProcessInfo.processInfo.environment["AULA_DEBUG_LID"] != nil {
            let dump = languages.indices.map { "\(languages[$0].name)=\(scores[$0].map { String(format: "%.2f", $0) } ?? "-")「\(String(segment[$0].suffix(24)))」" }
            print("LID " + dump.joined(separator: "  "))
        }
        guard let best = scores.indices.max(by: { (scores[$0] ?? -1) < (scores[$1] ?? -1) }),
              let bestScore = scores[best] else { return }
        let activeScore = scores[active] ?? 0
        if lockWhenConfident { checkConfidence(scores: scores, letters: sampleLetters) }
        if locked { return }
        guard best != active, bestScore >= 0.7, activeScore < 0.4 else {
            pendingSwitch = nil
            return
        }
        let votes = (pendingSwitch?.index == best ? pendingSwitch!.votes : 0) + 1
        pendingSwitch = (best, votes)
        guard votes >= 2 else { return }
        pendingSwitch = nil
        switchTo(best, scores: scores)
    }

    /// 锁定后也不完全闭眼：识别器听到别的语言时，吐出来的字常常就是那种语言
    /// （实测西语识别器听英语，出来的是通顺的英语）。只看这一个识别器的字，几乎不费电；
    /// 连续两次不像自己这种语言（≤0.2）、像别的候选语言（≥0.5），就重新同时听，让正常的切换接手。
    /// 误解锁代价很小：几秒后又会认准、重新锁定。
    private var driftVotes = 0
    private func watchLockedLanguage() {
        let current = segment[active]
        guard current.filter({ $0.isLetter }).count >= (languages[active].isCJK ? 6 : 20) else { return }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = languages.map(\.nl)
        recognizer.processString(String(current.suffix(70)))
        let hypotheses = recognizer.languageHypotheses(withMaximum: languages.count)
        let mine = hypotheses[languages[active].nl] ?? 0
        let other = hypotheses.filter { $0.key != languages[active].nl }.max { $0.value < $1.value }
        if ProcessInfo.processInfo.environment["AULA_DEBUG_LID"] != nil {
            print("LOCKED \(languages[active].name)=\(String(format: "%.2f", mine)) 其它最高=\(other.map { "\($0.key.rawValue) \(String(format: "%.2f", $0.value))" } ?? "-")")
        }
        if let other, other.value >= 0.5, mine < 0.2 {
            driftVotes += 1
            if driftVotes >= 2 {
                driftVotes = 0
                AppLog.write("speech-v2: 锁定的\(languages[active].name)识别器听到的像 \(other.key.rawValue)，重新识别语言")
                relisten()
                onUnlocked?()
            }
        } else {
            driftVotes = 0
        }
    }

    /// 锁定后有人在讲、锁定的识别器却一个字都不出（比如锁在西语、老师改讲中文）：
    /// 有声音的时间攒够 5 秒还没出字，就重新识别
    private var voicedWithoutText: Double = 0
    private var lastActiveText = ""
    private func noteAudio(seconds: Double, voiced: Bool) {
        guard locked else { voicedWithoutText = 0; return }
        if voiced { voicedWithoutText += seconds }
        if voicedWithoutText >= 5 {
            AppLog.write("speech-v2: 锁定的\(languages[active].name)识别器听了 5 秒有声音的音频没出字，重新识别语言")
            relisten()
            onUnlocked?()
        }
    }

    /// 当前语言连续几次判得很稳（够长的一段话、它自己 ≥0.85、别的都不像）就锁定
    private func checkConfidence(scores: [Double?], letters: [Int]) {
        let language = languages[active]
        let enough = letters[active] >= (language.isCJK ? 12 : 40)
        let mine = scores[active] ?? 0
        let othersQuiet = scores.indices.allSatisfy { $0 == active || (scores[$0] ?? 0) < 0.3 }
        confidentVotes = enough && mine >= 0.85 && othersQuiet ? confidentVotes + 1 : 0
        if confidentVotes >= 3 { lock() }
    }

    private func switchTo(_ index: Int, scores: [Double?]) {
        let detail = zip(languages, scores).map { language, score in
            "\(language.name)=\(score.map { String(format: "%.2f", $0) } ?? "-")"
        }.joined(separator: " ")
        AppLog.write("speech-v2: 语言切换 \(languages[active].name) → \(languages[index].name)（\(detail)）")
        active = index
        confidentVotes = 0
        lastPartial = ""
        let backlog = unshown[index]
            .filter { Date().timeIntervalSince($0.at) <= 10 }
            .map(\.text).joined(separator: " ")
        unshown[index] = []
        if backlog.isEmpty {
            onLanguageChange?(languages[index], segment[index])
        } else {
            // 新识别器切换前已经说完的句子：先对齐（跳过旧识别器已上屏的部分），再当作定稿补上
            onLanguageChange?(languages[index], backlog)
            onFinal?(backlog)
        }
        // 新语言识别器手上已有的草稿立刻上屏
        if !segment[index].isEmpty {
            lastPartial = segment[index]
            onPartial?(segment[index])
        }
    }

    /// 喂 16kHz 单声道 Int16 PCM。
    /// 识别器要的格式实测就是 16k/1ch/Int16，格式一致时直接投，不再 Int16→Float→Int16 来回转。
    /// 识别器还没就绪（第一次用在下载语音模型）时收到的声音：先存着，就绪后补喂，不丢开头
    var onStatus: ((String?) -> Void)?
    private let pendingLock = NSLock()
    private var pending: [Int16] = []
    private static let pendingLimit = 16000 * 600      // 最多存 10 分钟

    private func flushPending() {
        pendingLock.lock()
        let backlog = pending
        pending = []
        pendingLock.unlock()
        guard !backlog.isEmpty else { return }
        AppLog.write("speech-v2: 识别器就绪，补喂开头 \(backlog.count / 16000)s 的声音")
        var index = 0
        while index < backlog.count {
            let end = min(index + 16000, backlog.count)
            feed(int16: Array(backlog[index..<end]))
            index = end
        }
    }

    func feed(int16 samples: [Int16]) {
        if lockWhenConfident, !samples.isEmpty {
            var energy: Double = 0
            for sample in samples { energy += Double(sample) * Double(sample) }
            let rms = (energy / Double(samples.count)).squareRoot()
            let seconds = Double(samples.count) / 16000
            DispatchQueue.main.async { [weak self] in self?.noteAudio(seconds: seconds, voiced: rms > 600) }
        }
        guard !samples.isEmpty else { return }
        guard let target = targetFormat, let continuation else {
            pendingLock.lock()
            if pending.count < Self.pendingLimit { pending.append(contentsOf: samples) }
            pendingLock.unlock()
            return
        }

        let source = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                   sampleRate: 16000, channels: 1, interleaved: true)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source,
                                            frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }

        if source == target {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || sourceFormat != source {
            converter = AVAudioConverter(from: source, to: target)
            sourceFormat = source
        }
        let ratio = target.sampleRate / source.sampleRate
        guard let converter,
              let out = AVAudioPCMBuffer(pcmFormat: target,
                                         frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 512) else { return }
        var error: NSError?
        var supplied = false
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: out))
        }
    }

    func stop() {
        continuation?.finish()
        continuation = nil
        consumers.forEach { $0.cancel() }
        consumers = []
        transcribers = []
        analyzer = nil
    }
}
