import Foundation
import Speech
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

    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var consumer: Task<Void, Never>?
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

    func start(locale: String) -> String? {
        AppLog.write("speech-v2: 授权状态 \(SFSpeechRecognizer.authorizationStatus().rawValue)（新引擎不依赖它）")

        lastPartial = ""
        let identifier = locale.replacingOccurrences(of: "-", with: "_")
        let language = Locale(identifier: identifier)

        let transcriber = SpeechTranscriber(
            locale: language,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        self.transcriber = transcriber

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer

        // 起结果消费
        consumer = Task { [weak self] in
            guard let transcriber = self?.transcriber else { return }
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    guard !text.isEmpty else { continue }
                    await MainActor.run {
                        if result.isFinal {
                            AppLog.write("speech-v2: 定稿「\(String(text.prefix(40)))」")
                            self?.lastPartial = ""
                            self?.onFinal?(text)
                        } else if text != self?.lastPartial {
                            self?.lastPartial = text
                            self?.onPartial?(text)
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self?.onError?("识别流中断：\(error.localizedDescription)")
                }
            }
        }

        // 异步启动：targetFormat 要 await 拿，start(inputSequence:) 也是 async
        Task { [weak self] in
            guard let self, let analyzer = self.analyzer else { return }
            await Self.prepareAssets(locale: language, transcriber: transcriber)
            if let contextual = self.contextualStrings, !contextual.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = contextual
                try? await analyzer.setContext(context)
            }
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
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
        consumer?.cancel()
        consumer = nil
        transcriber = nil
        analyzer = nil
    }
}
