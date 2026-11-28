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
    private var lastJudgeAt = Date.distantPast
    private var pendingSwitch: (index: Int, votes: Int)?
    /// 语言切换了：新语言 + 新识别器手上已有的草稿（其中前半段可能已经由旧识别器上过屏）
    var onLanguageChange: ((SpokenLanguage, String) -> Void)?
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
    static func prepareAssets(locale: Locale, transcriber: SpeechTranscriber) async {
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
                try await request.downloadAndInstall()
            }
            AppLog.write("speech-v2: 模型状态 \(await AssetInventory.status(forModules: [transcriber]))")
        } catch {
            AppLog.write("speech-v2: 模型下载失败 \(error.localizedDescription)")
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
        pendingSwitch = nil

        let transcribers = languages.map { language in
            SpeechTranscriber(
                locale: Locale(identifier: language.id.replacingOccurrences(of: "-", with: "_")),
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange]
            )
        }
        self.transcribers = transcribers
        let analyzer = SpeechAnalyzer(modules: transcribers)
        self.analyzer = analyzer

        // 每种语言一个结果消费者
        consumers = transcribers.enumerated().map { index, transcriber in
            Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        let text = String(result.text.characters)
                        guard !text.isEmpty else { continue }
                        await MainActor.run { self?.receive(index: index, text: text, isFinal: result.isFinal) }
                    }
                } catch {
                    await MainActor.run { self?.onError?("识别流中断：\(error.localizedDescription)") }
                }
            }
        }

        // 异步启动：targetFormat 要 await 拿，start(inputSequence:) 也是 async
        Task { [weak self] in
            guard let self, let analyzer = self.analyzer else { return }
            for (language, transcriber) in zip(languages, transcribers) {
                await Self.prepareAssets(
                    locale: Locale(identifier: language.id.replacingOccurrences(of: "-", with: "_")),
                    transcriber: transcriber)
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
            await MainActor.run { self.continuation = continuation }
            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                await MainActor.run { self.onError?("启动识别器失败：\(error.localizedDescription)") }
            }
        }
        return nil
    }

    // MARK: - 结果与语言判定

    private func receive(index: Int, text: String, isFinal: Bool) {
        guard index < segment.count else { return }
        if isFinal {
            history[index] = String((history[index] + " " + text).suffix(160))
            segment[index] = ""
        } else {
            segment[index] = text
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
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = languages.map(\.nl)
        var scores: [Double?] = []
        for (index, language) in languages.enumerated() {
            // 只看最近约 70 个字符；当前这段够长时只看当前这段，不带历史。
            // 历史里是这个识别器之前听别的语言时吐出的字，混进来会让切换慢好几秒（实测 5–8 秒）
            let current = segment[index]
            // 当前这段一个字都没有：这个识别器没听出东西（比如西语识别器听中文），
            // 不能拿它以前的历史来算分——历史全是西语，会让西语一直"赢"、永远不切换
            //（只剩标点也算没听出东西：实测西语识别器听中文时草稿只有一个 "."）
            guard current.contains(where: { $0.isLetter }) else { scores.append(nil); continue }
            let source = current.filter { $0.isLetter }.count >= (language.isCJK ? 6 : 15)
                ? current : history[index] + " " + current
            let sample = String(source.suffix(70))
            let letters = sample.filter { $0.isLetter }.count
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

    private func switchTo(_ index: Int, scores: [Double?]) {
        let detail = zip(languages, scores).map { language, score in
            "\(language.name)=\(score.map { String(format: "%.2f", $0) } ?? "-")"
        }.joined(separator: " ")
        AppLog.write("speech-v2: 语言切换 \(languages[active].name) → \(languages[index].name)（\(detail)）")
        active = index
        lastPartial = ""
        onLanguageChange?(languages[index], segment[index])
        // 新语言识别器手上已有的草稿立刻上屏
        if !segment[index].isEmpty {
            lastPartial = segment[index]
            onPartial?(segment[index])
        }
    }

    /// 喂 16kHz 单声道 Int16 PCM。
    /// 识别器要的格式实测就是 16k/1ch/Int16，格式一致时直接投，不再 Int16→Float→Int16 来回转。
    func feed(int16 samples: [Int16]) {
        guard !samples.isEmpty,
              let target = targetFormat,
              let continuation else { return }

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
