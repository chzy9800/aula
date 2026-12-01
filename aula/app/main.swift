// aula 原生应用（B 路线 P0）：菜单栏常驻 + 服务状态窗。
//
// 这一版只做地基：内嵌 Python sidecar 的生命周期。课堂界面与讲义工作区在后续迭代，
// 但 sidecar 一旦稳了，它们就只是「连上 baseURL 画 UI」。
//
// 两种运行方式：
//   aula.app                正常 GUI（双击）
//   aula --probe            命令行自检：起 sidecar → 等健康 → 建课堂 → 停 → 报耗时
//                           （无 GUI，可进 CI，也是「冷启动 ≤4s」指标的测法）
//
// 编译打包见 scripts/build_app.sh。

import Foundation
import AppKit
import Combine
import SwiftUI
import AVFoundation
import Carbon.HIToolbox

// MARK: - 命令行自检

/// 只有一个目的：把「双击到能用」的时间量出来，不靠感觉。
func runProbe() -> Int32 {
    let sidecar = Sidecar()
    sidecar.onStateChange = { state, text in
        FileHandle.standardError.write("【probe】\(state.rawValue): \(text)\n".data(using: .utf8)!)
    }
    let t0 = Date()
    sidecar.start()

    // 冷启动上限 45 秒（首次要下/加载 whisper 模型），超时按失败算
    while Date().timeIntervalSince(t0) < 45 {
        if sidecar.state == .ready { break }
        if sidecar.state == .failed { break }
        Thread.sleep(forTimeInterval: 0.1)
    }

    guard sidecar.state == .ready else {
        print("PROBE FAIL: \(sidecar.statusText)")
        sidecar.stop()
        return 1
    }

    print("PROBE OK")
    print("  port: \(sidecar.port)")
    print("  cold_start_ms: \(sidecar.coldStartMs)")
    print("  base_url: \(sidecar.baseURL)")

    // 顺手验一个业务接口：能建课堂才算真的可用，不是只有 /health 通
    if let session = Sidecar.post(sidecar.baseURL + "/api/sessions", payload: ["title": "冷启动自检"]) {
        print("  session_created: \(session["id"] as? String ?? "?")")
        if let sid = session["id"] as? String {
            _ = Sidecar.get(sidecar.baseURL + "/api/sessions/\(sid)", timeout: 5)
        }
    } else {
        print("PROBE FAIL: 建课堂失败")
        sidecar.stop()
        return 1
    }

    // 停服务并确认进程真的没了：残留的 sidecar 会一直占着 8781 和 SQLite
    sidecar.stopAndWait()
    let leftover = shellOutput("/usr/bin/pgrep", ["-f", "aula serve --host 127.0.0.1 --port \(sidecar.port)"]).trimmingCharacters(in: .whitespacesAndNewlines)
    print("  leftover_pids: \(leftover.isEmpty ? "none" : leftover)")
    let ok = leftover.isEmpty
    print(ok ? "PROBE CLEAN" : "PROBE FAIL: sidecar 进程残留")
    return ok ? 0 : 1
}

func shellOutput(_ path: String, _ args: [String]) -> String {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8) ?? ""
}

// MARK: - 课堂链路自检

/// 转 RunLoop 而不是 Thread.sleep：URLSession/主队列回调要在这段时间里跑完，
/// 用 sleep 会把 WS 事件全堵在队列里，自检必然超时。
func pump(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
}

/// 无 UI 跑通整条课堂链路：起服务 → 建课堂 → 连 WS → 发真实西语 PCM → 断言三层消息。
/// 这条命令就是「界面能上课」的前置条件，进了 CI 就不用人肉点按钮。
func runClassProbe(_ pcmDir: String, withDigest: Bool = false, priority: String = "quality") -> Int32 {
    let sidecar = Sidecar()
    sidecar.start()
    var waited = 0.0
    while sidecar.state != .ready && sidecar.state != .failed && waited < 45 {
        pump(0.2)
        waited += 0.2
    }
    guard sidecar.state == .ready else {
        print("PROBE FAIL: sidecar 未就绪（\(sidecar.statusText)）")
        sidecar.stopAndWait()
        return 1
    }
    print("  sidecar: \(sidecar.coldStartMs)ms · port \(sidecar.port)")

    guard let session = Sidecar.post(sidecar.baseURL + "/api/sessions",
                                    payload: ["title": "课堂链路自检"]),
          let sid = session["id"] as? String else {
        print("PROBE FAIL: 建课堂失败")
        sidecar.stopAndWait()
        return 1
    }

    var readyCount = 0
    var partials = 0
    var transcripts = 0
    var translations = 0
    var deltas = 0
    var fastFirst = 0   // transcript 自带译文（speed 模式的首译）
    var errors: [String] = []
    var sources: [Int: String] = [:]
    var targets: [Int: String] = [:]
    var refined: Set<Int> = []

    let realtime = RealtimeClient()
    realtime.onEvent = { event in
        switch event {
        case .ready:
            readyCount += 1
        case .partial:
            partials += 1
        case .transcript(let seq, _, let source, let target, _, _):
            transcripts += 1
            sources[seq] = source
            if !target.isEmpty {
                targets[seq] = target
                fastFirst += 1        // speed 模式：译文随原文一起到
            }
        case .translationDelta:
            deltas += 1
        case .translation(let seq, let target):
            translations += 1
            refined.insert(seq)
            if !target.isEmpty { targets[seq] = target }
        case .error(let message):
            errors.append(message)
        default:
            break
        }
    }
    realtime.connect(baseURL: sidecar.baseURL, sessionId: sid)
    pump(2)
    // 声明本次运行的翻译档位（和 app 里的做法一致）
    realtime.sendText("{\"output_mode\":\"bilingual\"}")
    realtime.sendText("{\"translation_priority\":\"\(priority)\"}")
    pump(0.3)

    guard readyCount > 0 else {
        print("PROBE FAIL: 没收到 ready")
        realtime.disconnect()
        sidecar.stopAndWait()
        return 1
    }

    var clock: UInt32 = 0
    for index in 1...3 {
        let path = (pcmDir as NSString).appendingPathComponent("s\(index).raw")
        guard let pcm = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            print("PROBE FAIL: 读不到 \(path)")
            break
        }
        // 先发草稿帧（前 65%），再发定稿帧——和真实录音的时序一致
        let cut = pcm.count * 65 / 100
        let draftMs = UInt32(cut / 32)
        realtime.send(VadSegmenter.frame(pcm: Data(pcm.prefix(cut)),
                                        startMs: clock, endMs: clock + draftMs, flags: 1))
        // 草稿要 1.2s 才可能被 partial_worker 处理完（轮询 0.12s + ASR 0.9s）
        pump(1.2)
        let fullMs = UInt32(pcm.count / 32)
        realtime.send(VadSegmenter.frame(pcm: pcm, startMs: clock, endMs: clock + fullMs, flags: 0))
        clock += fullMs
        // 段间等 4s：一句的处理链是 ASR 0.9s + 精译 2.5s，等太短下一句草稿必被定稿挤掉
        pump(4)
    }
    realtime.flush()
    pump(8)
    realtime.disconnect()

    // 验收口径（按服务端的真实语义，不是想当然）：
    //   · 每句都必须有 transcript 且 target 非空——粗译随原文一起到，空译文就是丢内容
    //   · partial 是"尽力而为"：定稿优先、草稿让路是设计意图（server.py 里明写），不能要求条数
    //   · translation 只在精译 != 粗译时才推（省一次回填闪烁），所以条数 ≤ transcript 数是正常的
    let missingTranslation = sources.keys.filter { (targets[$0] ?? "").isEmpty }
    print("--- 课堂链路 ---")
    print("  ready: \(readyCount)   档位: \(priority)")
    print("  transcript 自带译文（首译）: \(fastFirst) / \(transcripts)")
    print("  partial(草稿，尽力而为): \(partials)")
    print("  transcript(定稿): \(transcripts)")
    print("  translation_delta(流式增量): \(deltas)")
    print("  translation(收尾完整): \(translations)  seq: \(refined.sorted())")
    for seq in sources.keys.sorted() {
        let src = sources[seq] ?? ""
        let tgt = targets[seq] ?? ""
        print("  [\(seq)] \(src.prefix(52))")
        print("       → \(tgt.prefix(30))")
    }
    if !errors.isEmpty { print("  errors: \(errors)") }
    if !missingTranslation.isEmpty { print("  缺译文的 seq: \(missingTranslation.sorted())") }

    // 听课记录：整条链路最后一步，也是最容易"以为通了其实没通"的一步
    var digestOK = true
    if withDigest {
        print("--- 听课记录 ---")
        var markdown: String?
        var failure: String?
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Sidecar.post(sidecar.baseURL + "/api/sessions/\(sid)/digest",
                                      payload: [:], timeout: 180)
            if let md = result?["markdown"] as? String, !md.isEmpty {
                markdown = md
            } else {
                failure = "接口返回空或失败"
            }
            semaphore.signal()
        }
        // 同步等：Sidecar.post 阻塞的是后台线程，主线程在这里等不会死锁
        _ = semaphore.wait(timeout: .now() + 200)
        if let md = markdown {
            print("  markdown: \(md.count) 字符")
            let preview = md.prefix(240).replacingOccurrences(of: "\n", with: "⏎")
            print("  开头: \(preview)")
        } else {
            print("  FAIL: \(failure ?? "超时")")
            digestOK = false
        }
    }

    sidecar.stopAndWait()
    let ok = transcripts >= 3 && missingTranslation.isEmpty && errors.isEmpty && digestOK
    print(ok ? "PROBE OK" : "PROBE FAIL: 消息不完整")
    return ok ? 0 : 1
}

/// 把上课界面渲染成 PNG（不需要屏幕录制权限，用视图自身缓存）。
/// 用途：改完 UI 先看图，而不是起 app 逐个点。第二个参数是要灌多少条（长列表基准）。
func runRenderPreview(_ outputPath: String, count: Int = 3, listening: Bool = true) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let store = ClassStore(sidecar: Sidecar())
    let t0 = Date()
    store.loadDemoLines(count: count, listening: listening)

    let hosting = NSHostingView(rootView: ClassView(store: store, style: store.style, settings: store.settings, providerStore: ProviderStore(baseURL: { "" })))
    if ProcessInfo.processInfo.arguments.contains("dark") {
        hosting.appearance = NSAppearance(named: .darkAqua)
    }
    hosting.frame = NSRect(x: 0, y: 0, width: 780, height: 560)
    let window = NSWindow(contentRect: hosting.frame,
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hosting
    window.orderBack(nil)
    hosting.layoutSubtreeIfNeeded()
    // 计时只算注入 + 同步布局，不含这段等待（否则数字里掺了 1.2s 白等，自欺欺人）
    let layoutMs = Int(Date().timeIntervalSince(t0) * 1000)
    pump(1.2)

    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
        print("PREVIEW FAIL: 拿不到位图")
        return 1
    }
    let t1 = Date()
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    let drawMs = Int(Date().timeIntervalSince(t1) * 1000)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        print("PREVIEW FAIL: PNG 编码失败")
        return 1
    }
    do {
        try data.write(to: URL(fileURLWithPath: outputPath))
    } catch {
        print("PREVIEW FAIL: 写文件 \(error.localizedDescription)")
        return 1
    }
    print("PREVIEW OK: \(outputPath) (\(data.count / 1024)KB)")
    print("  lines: \(count)  注入+布局: \(layoutMs)ms  绘制: \(drawMs)ms")
    return 0
}

/// 权限与运行环境自检。
/// 为什么值得单独一条命令：TCC 认的是**运行它的进程身份**——从终端跑 `--probe`，
/// 权限会记到终端头上；只有从 .app 里跑才记到 bundle id。这条命令把这件事说清楚。
func runPermissionProbe() -> Int32 {
    print("--- 运行环境 ---")
    print("  bundle_id: \(Bundle.main.bundleIdentifier ?? "无（命令行运行，TCC 会记到终端上）")")
    print("  bundle_path: \(Bundle.main.bundlePath)")

    print("--- 权限 ---")
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: print("  麦克风: 已授权")
    case .notDetermined: print("  麦克风: 未申请（首次点「开始听课」会弹窗）")
    case .denied: print("  麦克风: 已拒绝 → 系统设置 → 隐私与安全性 → 麦克风，勾上 aula")
    case .restricted: print("  麦克风: 被系统策略限制")
    @unknown default: print("  麦克风: 未知状态")
    }

    let screenGranted = CGPreflightScreenCaptureAccess()
    print("  屏幕录制: \(screenGranted ? "已授权" : "未授权（抓系统声音/网课音频需要它；只用麦克风不需要）")")

    print("--- 系统音频捕获 (ScreenCaptureKit) ---")
    if screenGranted {
        print("  已授权，可直接用 SCStream 抓系统声音")
    } else {
        print("  需先授权：点一次「抓系统声音」会让系统弹窗，或去 系统设置 → 隐私与安全性 → 屏幕录制")
    }
    print("  ⚠️ 从终端跑本命令得到的授权状态属于终端，不代表 aula.app 已授权")
    return 0
}

/// 系统声音捕获自检（终端可跑，用终端的屏幕录制权限验证代码通路）。
/// app 内的授权要另算——TCC 认负责进程。
func runSystemAudioProbe(seconds: Double) -> Int32 {
    // SCShareableContent 要走 WindowServer：命令行进程必须先初始化图形会话，
    // 否则断言失败 CGS_REQUIRE_INIT（did_initialize）。不需要窗口，只要 shared 实例。
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    print("--- 系统声音捕获 ---")
    let granted = SystemAudioSource.hasPermission()
    print("  屏幕录制: \(granted ? "已授权" : "未授权")")
    if !granted {
        print("  ⚠️ 先给运行本命令的终端勾上「屏幕录制」，再重跑")
        return 2
    }
    if seconds <= 0 {
        print("  只查权限，不捕获")
        return 0
    }

    let source = SystemAudioSource()
    let lock = NSLock()
    var totalSamples = 0
    var chunks = 0
    var peak = 0
    source.onSamples = { samples in
        lock.lock()
        totalSamples += samples.count
        chunks += 1
        peak = max(peak, samples.map { abs(Int($0)) }.max() ?? 0)
        lock.unlock()
    }
    source.onFailure = { message in
        print("  FAIL: \(message)")
    }

    var done = false
    Task {
        do {
            try await source.start()
            print("  已开始捕获 \(Int(seconds))s——让电脑播放点声音（音乐/视频/TTS 都行）…")
        } catch {
            print("  start FAIL: \(error.localizedDescription)")
            done = true
            return
        }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        source.stop()
        done = true
    }
    while !done { pump(0.1) }

    lock.lock()
    let samples = totalSamples, chunkCount = chunks, peakValue = peak
    lock.unlock()
    print("  格式: \(source.formatDescription.isEmpty ? "未收到音频" : source.formatDescription)")
    print("  samples: \(samples)（≈\(String(format: "%.1f", Double(samples) / 16000))s）  chunks: \(chunkCount)  peak: \(peakValue)")
    let ok = samples > 0 && chunkCount > 0
    print(ok ? "PROBE OK" : "PROBE FAIL: 没抓到音频（电脑当时是否在出声？）")
    if ok && peakValue == 0 {
        print("  提示：峰值 0 = 流在但全静音。两种可能——当时没声音，或运行环境拿不到系统音频（受限沙箱会这样）")
    }
    return ok ? 0 : 1
}

/// 设置窗口渲染自检：改完设置布局先看图
func runRenderSettings(_ outputPath: String, category: String, lang: String = "zh") -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    // 允许自检时切语言：L10n 的便捷形式读的是 UserDefaults
    UserDefaults.standard.set(lang, forKey: "aula.settings.uiLanguage")
    let model = SettingsModel()
    if let parsed = SettingsModel.Category(rawValue: category) { model.category = parsed }
    let store = ClassStore(sidecar: Sidecar())
    let hosting = NSHostingView(rootView: SettingsView(model: model, settings: store.settings,
                                                       style: store.style, classStore: store,
                                                       modelStore: ModelStore(baseURL: { "" }),
                                                       providerStore: ProviderStore(baseURL: { "" })))
    if ProcessInfo.processInfo.arguments.contains("dark") {
        hosting.appearance = NSAppearance(named: .darkAqua)
    }
    hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
    let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.contentView = hosting
    window.orderBack(nil)
    hosting.layoutSubtreeIfNeeded()
    pump(0.8)

    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
        print("PREVIEW FAIL: 拿不到位图")
        return 1
    }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    guard let data = rep.representation(using: .png, properties: [:]),
          (try? data.write(to: URL(fileURLWithPath: outputPath))) != nil else {
        print("PREVIEW FAIL: 写文件失败")
        return 1
    }
    print("PREVIEW OK: \(outputPath) (\(data.count / 1024)KB)")
    return 0
}

/// Apple 本地翻译自检：验证 TranslationSession 桥接是否真的能翻
func runAppleTranslateProbe() -> Int32 {
    _ = NSApplication.shared
    setbuf(stdout, nil)
    print("--- Apple 本地翻译 ---")
    guard #available(macOS 15.0, *) else {
        print("需要 macOS 15+")
        return 1
    }
    let translator = AppleTranslator.shared
    // 建一个可见窗口挂 hook（模拟主界面）
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 360, height: 240),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "翻译探针"
    window.contentView = NSHostingView(rootView: TranslationHook(translator: translator))
    window.orderFrontRegardless()
    window.makeKeyAndOrderFront(nil)
    // 先让 SwiftUI 把 hook 渲染出来、订阅上 configuration，再触发
    for _ in 0..<10 {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    translator.activate(source: "es", target: "zh-Hans")
    for _ in 0..<10 {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }

    let samples = [
        "La instalación eléctrica de la vivienda tiene dos tipos de corriente.",
        "Antes de manipular el cuadro eléctrico hay que consignar la instalación.",
    ]
    var results: [String?] = []
    for text in samples {
        var got: String?
        var done = false
        translator.translate(text) { value in
            got = value
            done = true
        }
        let deadline = Date().addingTimeInterval(20)
        while !done && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        results.append(got)
        print("原文: \(text)")
        print("译文: \(got ?? "（失败/超时）")")
    }
    let ok = results.contains { $0 != nil }
    print("PROBE \(ok ? "OK" : "FAIL")")
    return ok ? 0 : 1
}

/// 只查语言包状态，不碰 TCC（不需要授权，不会崩）
func runAppleAssetsProbe() -> Int32 {
    _ = NSApplication.shared
    setbuf(stdout, nil)
    print("--- Apple 语言资源 ---")
    print("语音识别授权: \(AppleSpeech.authorizationStatus().rawValue)  (3=authorized, 0=未询问)")
    for code in ["es-ES", "en-US", "zh-CN"] {
        let installed = AppleSpeech.assetInstalled(locale: code)
        let text = installed == nil ? "本机不支持" : (installed! ? "已下载" : "未下载")
        print("语言包 \(code): \(text)")
    }
    if #available(macOS 15.0, *) {
        let pairs = [("es", "zh-Hans"), ("en", "zh-Hans"), ("es", "en")]
        for pair in pairs {
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            Task {
                ok = await AppleTranslator.availability(source: pair.0, target: pair.1)
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            print("翻译 \(pair.0) → \(pair.1): \(ok ? "可用" : "需要下载语言包")")
        }
    } else {
        print("翻译: 系统低于 macOS 15，不支持")
    }
    print("PROBE OK")
    return 0
}


/// Apple 语音识别自检：授权 → 语言包可用性 → 识别样例
func runAppleSpeechProbe(_ wavPath: String) -> Int32 {
    // 语音识别走 TCC，需要 NSApplication 已初始化；否则进程直接 abort
    _ = NSApplication.shared
    setbuf(stdout, nil)
    print("--- Apple 语音识别 ---")
    print("授权状态: \(AppleSpeech.authorizationStatus().rawValue)  (3=authorized)")
    if AppleSpeech.authorizationStatus() != .authorized {
        print("正在请求授权（首次会弹系统窗口）…")
        print("结果: \(AppleSpeech.requestAuthorization())")
    }
    for code in ["es-ES", "en-US", "zh-CN"] {
        print("\(code): \(AppleSpeech.availability(locale: code))")
    }
    guard FileManager.default.fileExists(atPath: wavPath) else {
        print("样例不存在: \(wavPath)")
        return 1
    }
    guard let result = AppleSpeech.transcribeFile(path: wavPath, locale: "es-ES") else {
        print("识别失败：语言包可能未下载（设置 → 通用 → 语言与地区 里添加西语会触发下载）")
        return 1
    }
    print(String(format: "首字 %.2fs · 总 %.2fs", result.firstPartial, result.total))
    print("文本: \(result.text)")
    print("PROBE OK")
    return 0
}

/// 实时链路自检：wav 按真实语速（每 100ms 一块）喂给 SpeechAnalyzer，
/// 草稿按句切分 → Apple 翻译，打印每句原文/译文相对音频开始的时间。
/// 这条命令测的就是「老师说完一句，多久能看到译文」。
@available(macOS 26.0, *)
final class AppleLiveProbe {
    static let shared = AppleLiveProbe()
    private let speech = AppleSpeechV2()
    private var streamer = SentenceStreamer()
    private let translator = AppleTranslator.shared
    private var started = Date()
    private var commits = 0
    private var translated = 0
    private var feedDone = false

    private func stamp() -> String { String(format: "%6.2fs", Date().timeIntervalSince(started)) }

    /// 连放多段 wav（段间 1.5 秒静音）。环境变量 AULA_PROBE_LANGS=es-ES,en-US 指定候选语言（自动识别）。
    func run(_ paths: [String]) {
        setbuf(stdout, nil)
        var samples: [Int16] = []
        for path in paths {
            guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path),
                                              commonFormat: .pcmFormatInt16, interleaved: true),
                  file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(file.length)),
                  (try? file.read(into: buffer)) != nil else {
                print("需要 16k 单声道 wav: \(path)")
                exit(1)
            }
            samples += Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
            samples += [Int16](repeating: 0, count: 24000)
        }
        let ids = (ProcessInfo.processInfo.environment["AULA_PROBE_LANGS"] ?? "es-ES").split(separator: ",").map(String.init)
        let languages = ids.compactMap(SpokenLanguage.find)
        print("候选语言: \(languages.map(\.name).joined(separator: "/"))")
        translator.activate(source: languages[0].translationCode, target: "zh-Hans")
        speech.onPartial = { [weak self] text in
            guard let self else { return }
            let result = self.streamer.update(volatile: text)
            result.sentences.forEach(self.commit)
        }
        speech.onFinal = { [weak self] text in
            guard let self else { return }
            self.streamer.finish(final: text).forEach(self.commit)
        }
        speech.onLanguageChange = { [weak self] language, pending in
            guard let self else { return }
            print("\(self.stamp()) ★ 语言切换 → \(language.name)「\(pending)」")
            self.streamer.prime(shown: self.recentShown.suffix(3).joined(separator: " "), in: pending)
            self.translator.activate(source: language.translationCode, target: "zh-Hans")
        }
        speech.onError = { message in print("ERROR \(message)") }
        let env = ProcessInfo.processInfo.environment
        speech.lockWhenConfident = env["AULA_PROBE_LOCK"] != nil
        speech.onLocked = { [weak self] language in
            guard let self else { return }
            print("\(self.stamp()) 🔒 认准了：\(language.name)，只留这一种")
        }
        speech.onUnlocked = { [weak self] in
            guard let self else { return }
            print("\(self.stamp()) 🔓 听着像换语言了，重新识别")
        }
        if let seconds = env["AULA_PROBE_RELISTEN_AT"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + seconds) { [weak self] in
                guard let self else { return }
                print("\(self.stamp()) 🔓 重新识别语言")
                self.speech.relisten()
            }
        }
        if let failure = speech.start(languages: languages) { print("启动失败 \(failure)"); exit(1) }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.started = Date()
            var offset = 0
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
                let end = min(offset + 1600, samples.count)
                if offset < samples.count {
                    self.speech.feed(int16: Array(samples[offset..<end]))
                    offset = end
                    return
                }
                self.speech.feed(int16: [Int16](repeating: 0, count: 1600))
                if !self.feedDone {
                    self.feedDone = true
                    print("\(self.stamp()) —— 音频放完 ——")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        timer.invalidate()
                        self.speech.stop()
                        print("共 \(self.commits) 句，译出 \(self.translated) 句")
                        print(self.commits > 0 && self.translated == self.commits ? "PROBE OK" : "PROBE FAIL")
                        exit(self.commits > 0 && self.translated == self.commits ? 0 : 1)
                    }
                }
            }
        }
    }

    private var recentShown: [String] = []

    private func commit(_ sentence: String) {
        recentShown.append(sentence)
        commits += 1
        let index = commits
        print("\(stamp()) 原文#\(index) \(sentence)")
        if speech.languages.indices.contains(speech.active), speech.languages[speech.active].isTarget {
            translated += 1          // 讲的就是中文：和 aula 一样不翻译
            return
        }
        translator.translate(sentence) { [weak self] result in
            guard let self else { return }
            if result != nil { self.translated += 1 }
            print("\(self.stamp()) 译文#\(index) \(result ?? "（失败）")")
        }
    }
}

/// 全局快捷键自检：注册 → 报告 → 注销。
/// 真正的按键无法自动按，但「能不能注册」是这条链路唯一的失败点
/// （键位被别的应用占用时会返回 OSStatus），验证它就有意义。
func runHotKeyProbe() -> Int32 {
    let hotKey = HotKey(keyCode: kVK_ANSI_R, modifiers: HotKey.optionCommand) {
        print("  （触发了回调）")
    }
    hotKey.onRegisterFailed = { message in
        print("  FAIL: \(message)")
    }
    let ok = hotKey.register()
    print("--- 全局快捷键 ⌥⌘R ---")
    print("  register: \(ok ? "成功" : "失败")")
    hotKey.unregister()
    print("  已注销（避免占用组合键）")
    print(ok ? "PROBE OK" : "PROBE FAIL")
    return ok ? 0 : 1
}

/// 字幕浮窗渲染自检：灌 demo 数据 → 渲染成 PNG。
func runRenderCaption(_ outputPath: String) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let store = ClassStore(sidecar: Sidecar())
    store.loadDemoLines(count: 3)
    let panel = CaptionPanel(style: store.style)
    panel.bind(to: store)
    pump(0.4)

    guard panel.snapshot(to: outputPath) else {
        print("PREVIEW FAIL: 渲染或写文件失败")
        return 1
    }
    print("PREVIEW OK: \(outputPath)")
    print("  说明：毛玻璃材质在离屏渲染里会退化成纯色，图只验布局与文字")
    return 0
}

// MARK: - 状态窗

final class StatusWindowController: NSWindowController {

    private let dot = NSView()
    private let stateLabel = NSTextField(labelWithString: "未启动")
    private let detailLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 190),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "aula"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        build()
    }

    private func build() {
        guard let content = window?.contentView else { return }

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.backgroundColor = NSColor.systemGray.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        stateLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.maximumNumberOfLines = 2
        hintLabel.stringValue = "课堂界面与讲义工作区在后续迭代；现在这一版只保证服务随 app 起停。"

        let stack = NSStackView(views: [stateLabel, detailLabel, hintLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(dot)
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            dot.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),

            stack.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 19),
        ])
    }

    func apply(state: Sidecar.State, text: String, port: Int, coldStartMs: Int) {
        stateLabel.stringValue = text
        switch state {
        case .ready:
            dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        case .starting:
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        case .stopping:
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        case .failed:
            dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        case .stopped:
            dot.layer?.backgroundColor = NSColor.systemGray.cgColor
        }
        var lines: [String] = []
        if port > 0 { lines.append("127.0.0.1:\(port)") }
        if coldStartMs > 0 { lines.append("冷启动 \(coldStartMs)ms") }
        detailLabel.stringValue = lines.joined(separator: "　·　")
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu?
    private let menuBarPanel = MenuBarPanel()
    private let sidecar = Sidecar()
    private var statusWindow: StatusWindowController?
    private var classWindow: NSWindow?
    private var classToolbar: ClassToolbar?
    private var settingsWindow: NSWindow?
    private var libraryWindow: NSWindow?
    private let settings = AppSettings()
    private let captionStyle = CaptionStyle()
    private let speechOutput = SpeechOutput()
    private let settingsModel = SettingsModel()
    private lazy var libraryStore = makeLibraryStore()

    private func makeLibraryStore() -> TranscriptLibraryStore {
        let store = TranscriptLibraryStore(baseURL: { [weak self] in self?.sidecar.baseURL ?? "" })
        store.onDeleted = { [weak self] id in self?.classStore.forgetSession(id) }
        return store
    }

    private lazy var modelStore = ModelStore(baseURL: { [weak self] in
        self?.sidecar.baseURL ?? ""
    })
    private lazy var providerStore = ProviderStore(baseURL: { [weak self] in
        self?.sidecar.baseURL ?? ""
    })
    private lazy var classStore = ClassStore(sidecar: sidecar,
                                             settings: settings,
                                             style: captionStyle,
                                             speech: speechOutput)
    private lazy var captionPanel = CaptionPanel(style: captionStyle)
    private var listenHotKey: HotKey?
    /// ⌃⌥1/2/3：听课时在别的应用里（看课件、记 Notion）也能给刚说的那句打标记
    private var markHotKeys: [HotKey] = []
    private var logItem: NSMenuItem!
    private var iconCancellables: Set<AnyCancellable> = []
    private var captionItem: NSMenuItem!
    /// 信号源要留引用，否则被释放后 handler 不再触发
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 语音识别自检必须在 NSApp 事件循环里跑：TCC 弹窗要靠它显示，
        // 在 run() 之前调用会让进程直接 abort（踩过 exit 134）
        let launchArgs = ProcessInfo.processInfo.arguments
        if launchArgs.contains("--probe-apple-translate") {
            exit(runAppleTranslateProbe())
        }
        if launchArgs.contains("--probe-apple-assets") {
            exit(runAppleAssetsProbe())
        }
        if let index = launchArgs.firstIndex(of: "--probe-apple-live") {
            let paths = launchArgs[(index + 1)...].filter { $0.hasSuffix(".wav") }
            if #available(macOS 26.0, *) {
                AppleLiveProbe.shared.run(Array(paths))
                return
            }
            exit(1)
        }
        if let index = launchArgs.firstIndex(of: "--probe-class-apple") {
            // 整条上课链路自检：wav 按实时速度喂给 ClassStore（Apple 识别 + 录音 + 时间轴 + 入库）
            let wav = launchArgs.count > index + 1 ? launchArgs[index + 1] : ""
            let port = launchArgs.count > index + 2 ? Int(launchArgs[index + 2]) ?? 8791 : 8791
            ClassAppleProbe.shared.run(wav: wav, port: port)
            return
        }
        if let index = launchArgs.firstIndex(of: "--probe-recorder") {
            // 录音自检：把 wav 当课堂音频喂给 ClassRecorder 两轮，核对文件时长与时间轴续接。
            // 用法：aula --probe-recorder <16k 单声道 wav> <sidecar 地址>
            let wav = launchArgs.count > index + 1 ? launchArgs[index + 1] : ""
            let base = launchArgs.count > index + 2 ? launchArgs[index + 2] : "http://127.0.0.1:8780"
            exit(runRecorderProbe(wav: wav, baseURL: base))
        }
        if let index = launchArgs.firstIndex(of: "--probe-apple-speech") {
            let path = launchArgs.count > index + 1 ? launchArgs[index + 1] : "/tmp/aula-probe/s1.wav"
            let code = runAppleSpeechProbe(path)
            exit(code)
        }
        installSignalHandlers()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = MenuBarGlyph.image(.dimmed)
        statusItem.button?.toolTip = "aula · 课堂到笔记"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleStatusItemClick)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        buildMenu()

        sidecar.onStateChange = { [weak self] state, text in
            DispatchQueue.main.async {
                guard let self else { return }
                self.logItem.title = "服务：" + text
                self.statusWindow?.apply(state: state, text: text,
                                         port: self.sidecar.port,
                                         coldStartMs: self.sidecar.coldStartMs)
            }
        }
        sidecar.start()

        // 悬浮字幕窗：跟着 ClassStore 走，不自己维护数据
        captionPanel.bind(to: classStore)

        // 菜单栏面板：左键点图标弹出，能看状态和最近一句
        menuBarPanel.bind(to: classStore)
        menuBarPanel.onOpenClass = { [weak self] in self?.showClass(nil) }
        menuBarPanel.onOpenLibrary = { [weak self] in self?.showLibrary(nil) }
        menuBarPanel.onOpenSettings = { [weak self] in self?.showSettings(nil) }
        menuBarPanel.onToggleCaptions = { [weak self] in self?.toggleCaptions(nil) }

        // 菜单栏图标反映真实状态：空闲/录音/出错三态一眼可辨
        classStore.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshMenuIcon() }
            .store(in: &iconCancellables)
        sidecar.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshMenuIcon() }
            .store(in: &iconCancellables)
        refreshMenuIcon()

        // 全局快捷键 ⌥⌘R：Carbon 注册，不要辅助功能权限。
        // 注册失败必须让人知道——常驻应用静默失去快捷键等于功能缺失。
        listenHotKey = HotKey(keyCode: kVK_ANSI_R, modifiers: HotKey.optionCommand) { [weak self] in
            self?.toggleListening()
        }
        listenHotKey?.onRegisterFailed = { [weak self] message in
            DispatchQueue.main.async {
                self?.logItem.title = "服务：快捷键不可用（\(message)）"
            }
        }
        listenHotKey?.register()

        // 全局标记键 ⌃⌥1/2/3：只在听课时占用。
        // 之前是 ⌥⌘1/2/3 且常驻——那正是 Google Docs / Notion / Word 的「标题 1/2/3」，整台 Mac 上都被抢走了。
        let markKeys: [(Int, MarkKind)] = [(kVK_ANSI_1, .important), (kVK_ANSI_2, .confused), (kVK_ANSI_3, .exam)]
        markHotKeys = markKeys.map { key, kind in
            let hotKey = HotKey(keyCode: key, modifiers: controlKey | optionKey) { [weak self] in
                DispatchQueue.main.async { self?.classStore.markFromAnywhere(kind) }
            }
            hotKey.onRegisterFailed = { message in AppLog.write("hotkey: ⌃⌥ 标记键注册失败 \(message)") }
            return hotKey
        }
        classStore.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                let live = phase == .listening || phase == .starting
                self.markHotKeys.forEach { if live { $0.register() } else { $0.unregister() } }
                // 开始听课时，转录库里还在放的录音停下（否则会被录进新课）
                if live { self.libraryStore.review.player.pausePlayback() }
            }
            .store(in: &iconCancellables)
        classStore.onGlobalFeedback = { [weak self] kind, text in
            // 在 aula 里按的有界面上的提示；人在别的应用里才弹屏幕顶部的小提示
            guard !NSApp.isActive else { return }
            self?.markHUD.show(kind: kind, text: text)
        }
        installMainMenu()

        // 常驻类应用必须给首启反馈——菜单栏图标可能被折叠进「≫」，静默启动会像没打开。
        // 首启直接开上课界面：这是用户双击后真正想看的东西，服务状态窗退到菜单里。
        showClass(nil)
    }

    /// 菜单栏图标三态。用户扫一眼就知道现在是在录、闲置、还是出了问题。
    private func refreshMenuIcon() {
        // 和 App 图标同款的气泡：听课时实心，闲置空心，服务没好时半透明；出错用系统的警告三角
        let image: NSImage?
        switch classStore.phase {
        case .listening, .starting:
            image = MenuBarGlyph.image(.live)
        case .failed:
            image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "aula")
            image?.isTemplate = true
        case .stopping, .idle:
            image = MenuBarGlyph.image(sidecar.state == .ready ? .idle : .dimmed)
        }
        statusItem.button?.image = image
    }

    /// 全局热键与界面按钮共用一套判断：能停就停，能开就开，都不能就把界面亮出来说明原因。
    private func toggleListening() {
        if classStore.canStop {
            classStore.stop()
        } else if classStore.canStart {
            classStore.start()
        } else {
            showClass(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 听课中退出（⌘Q、关机、pkill）：录音要同步收尾，不然这段 m4a 打不开
        classStore.shutdown()
        // 全局热键要注销，否则同一个组合在下次启动前一直被占
        listenHotKey?.unregister()
        markHotKeys.forEach { $0.unregister() }
        // 不能省也不能异步：不留 sidecar 孤儿进程占着端口和 SQLite
        sidecar.stopAndWait()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// SIGTERM/SIGINT 走正常退出流程，这样 applicationWillTerminate 会被调用、sidecar 被清理。
    /// 不装的话 `pkill aula` 会直接杀进程，留下孤儿 sidecar 占着端口和 SQLite。
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                FileHandle.standardError.write("收到退出信号，正在停止服务…\n".data(using: .utf8)!)
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func buildMenu() {
        let menu = NSMenu()

        logItem = NSMenuItem(title: "服务：启动中…", action: nil, keyEquivalent: "")
        logItem.isEnabled = false
        menu.addItem(logItem)
        menu.addItem(.separator())

        menu.addItem(withTitle: "上课界面", action: #selector(showClass(_:)), keyEquivalent: "1")
            .target = self
        captionItem = menu.addItem(withTitle: "显示字幕浮窗", action: #selector(toggleCaptions(_:)), keyEquivalent: "2")
        captionItem.target = self
        menu.addItem(withTitle: "转录库", action: #selector(showLibrary(_:)), keyEquivalent: "4")
            .target = self
        menu.addItem(withTitle: "显示服务状态", action: #selector(showStatus(_:)), keyEquivalent: "3")
            .target = self
        menu.addItem(withTitle: "重置浮窗位置", action: #selector(resetFloatingFrame(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "设置…", action: #selector(showSettings(_:)), keyEquivalent: ",")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "引擎诊断…", action: #selector(showEngineDiagnosis(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "音频诊断…", action: #selector(runAudioDiagnosis(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "打开应用日志", action: #selector(openAppLog(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "打开服务日志", action: #selector(openLog(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "重启服务", action: #selector(restartSidecar(_:)), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 aula", action: #selector(quit(_:)), keyEquivalent: "q")
            .target = self

        // 不直接挂到 statusItem：左键要弹面板，右键才弹这个菜单
        statusMenu = menu
    }

    @objc private func handleStatusItemClick() {
        guard let event = NSApp.currentEvent else { return }
        let wantsMenu = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        if wantsMenu {
            // 临时挂上菜单再触发一次点击——这是让右键走系统菜单的标准做法
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if let button = statusItem.button {
            menuBarPanel.toggle(relativeTo: button)
        }
    }

    @objc private func showClass(_ sender: Any?) {
        if classWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "aula · 上课"
            window.isReleasedWhenClosed = false
            // 状态、语言、引擎、翻译放进系统原生工具栏，和红绿灯同一行。
            // 不能把普通 SwiftUI 控件画进标题栏区域：标题栏会截走点击，菜单点了没反应
            //（上一版就是这样）。工具栏项能正常点，外观也是系统的。
            window.titleVisibility = .hidden
            let toolbar = ClassToolbar(store: classStore, settings: settings, providerStore: providerStore)
            classToolbar = toolbar
            window.toolbar = toolbar.toolbar
            window.toolbarStyle = .unified
            window.minSize = NSSize(width: 760, height: 540)
            window.contentView = NSHostingView(rootView: ClassView(store: classStore, style: captionStyle, settings: settings, providerStore: providerStore,
                                          onOpenSettings: { [weak self] in self?.showSettings(nil) },
                                          onToggleCaptions: { [weak self] in self?.toggleCaptions(nil) },
                                          onDiagnose: { [weak self] in self?.runAudioDiagnosis(nil) },
                                          onOpenReview: { [weak self] id in self?.openReview(id) }))
            window.center()
            window.setFrameAutosaveName("aula.classWindow")     // 记住位置和大小
            classWindow = window
        }
        classWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "aula 设置"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(model: settingsModel,
                                                                     settings: settings,
                                                                     style: captionStyle,
                                                                     classStore: classStore,
                                                                     modelStore: modelStore,
                                                                     providerStore: providerStore))
            window.center()
            window.setFrameAutosaveName("aula.settingsWindow")
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 应用菜单 + 编辑菜单。aula 是菜单栏应用，之前没有主菜单——
    /// 结果笔记框里 ⌘V 粘贴、⌘C 复制、⌘Z 撤销、⌘A 全选全都不起作用（这些键靠「编辑」菜单分发）。
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "aula")
        appMenu.addItem(withTitle: "关于 aula", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设置…", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 aula", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 aula", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "窗口")
        window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }

    /// 全局标记的提示窗（屏幕顶部，不抢焦点）
    private lazy var markHUD = MarkHUD()

    /// 上课窗口 →「课后复习与 AI 分析」：转录库里选中这节课、直接看分析页
    private func openReview(_ sessionId: String?) {
        libraryStore.open(sessionId: sessionId, tab: .analysis)
        showLibrary(nil)
    }

    @objc private func showLibrary(_ sender: Any?) {
        if libraryWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "转录库"
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 900, height: 560)
            window.contentView = NSHostingView(rootView: TranscriptLibraryView(
                model: libraryStore, classStore: classStore,
                onOpenClass: { [weak self] in self?.showClass(nil) }))
            window.setContentSize(NSSize(width: 1080, height: 720))
            window.center()
            window.setFrameAutosaveName("aula.libraryWindow")
            // 关掉转录库窗口时录音也停：之前关了窗口还在放，找不到地方停
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.libraryStore.review.player.pausePlayback()
            }
            libraryWindow = window
        }
        libraryWindow?.makeKeyAndOrderFront(nil)
        libraryStore.reload()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func resetFloatingFrame(_ sender: Any?) {
        captionPanel.resetFrame()
    }

    @objc private func toggleCaptions(_ sender: Any?) {
        captionPanel.toggle()
        captionItem.title = captionPanel.visible ? "隐藏字幕浮窗" : "显示字幕浮窗"
    }

    /// 音频诊断：先讲清要做什么，再跑 6 秒捕获，最后按结果给出可执行的下一步。
    /// 用户报「系统声音识别不出」时，这一个入口能把三种原因分开。
    @objc private func showEngineDiagnosis(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "引擎诊断"
        alert.informativeText = classStore.engineDiagnosis()
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "复制")
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(classStore.engineDiagnosis(), forType: .string)
        }
    }

    @objc private func runAudioDiagnosis(_ sender: Any?) {
        let intro = NSAlert()
        intro.messageText = "音频诊断"
        intro.informativeText = """
        接下来 6 秒会捕获系统声音。
        请让电脑播放点声音（网课、视频、音乐都行），然后点「开始」。
        """
        intro.addButton(withTitle: "开始")
        intro.addButton(withTitle: "取消")
        guard intro.runModal() == .alertFirstButtonReturn else { return }

        classStore.diagnoseSystemAudio(seconds: 6) { [weak self] report in
            let result = NSAlert()
            result.messageText = "诊断结果"
            result.informativeText = report
            result.addButton(withTitle: "好")
            result.addButton(withTitle: "打开应用日志")
            if result.runModal() == .alertSecondButtonReturn {
                self?.openAppLog(nil)
            }
        }
    }

    @objc private func openAppLog(_ sender: Any?) {
        NSWorkspace.shared.open(AppLog.fileURL)
    }

    @objc private func showStatus(_ sender: Any?) {
        if statusWindow == nil { statusWindow = StatusWindowController() }
        statusWindow?.apply(state: sidecar.state, text: sidecar.statusText,
                            port: sidecar.port, coldStartMs: sidecar.coldStartMs)
        statusWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func restartSidecar(_ sender: Any?) {
        sidecar.restart()
    }

    @objc private func openLog(_ sender: Any?) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/aula/sidecar.log")
        NSWorkspace.shared.open(url)
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}

// MARK: - 入口

@main
final class AulaApp {
    static func main() {
        let args = CommandLine.arguments
        // 必须最先跑：--probe-class 这类自检路径不经过 AppSettings，
        // 但 Sidecar 读的是同一个 UserDefaults，迁移晚了就还拿着旧模型
        AppSettings.migrateLegacyAsrDefault()
        if args.contains("--probe") {
            exit(runProbe())
        }
        if let i = args.firstIndex(of: "--probe-class") {
            let dir = args.count > i + 1 ? args[i + 1] : "."
            let priority = args.contains("speed") ? "speed" : "quality"
            exit(runClassProbe(dir, withDigest: args.contains("digest"), priority: priority))
        }
        if let i = args.firstIndex(of: "--render-preview") {
            let path = args.count > i + 1 ? args[i + 1] : "/tmp/aula-preview.png"
            let count = args.count > i + 2 ? (Int(args[i + 2]) ?? 3) : 3
            let listening = !(args.count > i + 3 && args[i + 3] == "done")
            exit(runRenderPreview(path, count: count, listening: listening))
        }
        if args.contains("--probe-permissions") {
            exit(runPermissionProbe())
        }
        if args.contains("--probe-hotkey") {
            exit(runHotKeyProbe())
        }
        if let i = args.firstIndex(of: "--render-settings") {
            let path = args.count > i + 1 ? args[i + 1] : "/tmp/aula-settings.png"
            let category = args.count > i + 2 ? args[i + 2] : "session"
            let lang = args.count > i + 3 ? args[i + 3] : "zh"
            exit(runRenderSettings(path, category: category, lang: lang))
        }
        if let i = args.firstIndex(of: "--render-caption") {
            let path = args.count > i + 1 ? args[i + 1] : "/tmp/aula-caption.png"
            exit(runRenderCaption(path))
        }
        if let i = args.firstIndex(of: "--probe-system-audio") {
            let seconds = args.count > i + 1 ? (Double(args[i + 1]) ?? 6) : 6
            exit(runSystemAudioProbe(seconds: seconds))
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // 无 Dock 图标，常驻菜单栏
        app.run()
    }
}


/// --probe-recorder：录两段，检查 m4a 能读、时长对、第二段接在第一段后面
func runRecorderProbe(wav: String, baseURL: String) -> Int32 {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: wav), commonFormat: .pcmFormatInt16, interleaved: true),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buffer)) != nil, let channel = buffer.int16ChannelData,
          file.processingFormat.sampleRate == 16000 else {
        print("读不了 wav（要 16k 单声道）"); return 1
    }
    let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    guard let session = Sidecar.post(baseURL + "/api/sessions", payload: ["title": "录音自检"]),
          let sid = session["id"] as? String else { print("建课堂失败"); return 1 }
    let recorder = ClassRecorder()
    ClassRecorder.segmentSamples = 16000 * 4      // 自检时 4 秒一段，验证切段续接
    var paths: [String] = []
    for round in 1...2 {
        recorder.begin(sessionId: sid, baseURL: baseURL, save: true)
        print("第 \(round) 段：时间轴起点 \(recorder.offsetMs)ms")
        var i = 0
        while i < samples.count {
            let end = min(i + 1600, samples.count)
            recorder.append(Array(samples[i..<end]))
            i = end
        }
        print("  写完后 nowMs=\(recorder.nowMs)")
        recorder.finish(wait: true)
    }
    var ok = true
    var total = 0.0
    var expectedOffset = 0
    let detail = Sidecar.getAny(baseURL + "/api/sessions/\(sid)") as? [String: Any]
    let recs = detail?["recordings"] as? [[String: Any]] ?? []
    for rec in recs {
        let path = rec["path"] as? String ?? ""
        paths.append(path)
        let offset = rec["offset_ms"] as? Int ?? -1
        let duration = rec["duration_ms"] as? Int ?? 0
        if let check = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) {
            let seconds = Double(check.length) / check.fileFormat.sampleRate
            total += seconds
            print(String(format: "  %@：起点 %dms 时长 %dms，文件 %.2fs", (path as NSString).lastPathComponent, offset, duration, seconds))
            if abs(seconds * 1000 - Double(duration)) > 150 { ok = false; print("    时长对不上") }
        } else {
            print("  读不回 \(path)"); ok = false
        }
        if abs(offset - expectedOffset) > 5 { ok = false; print("    起点不连续：应为 \(expectedOffset)") }
        expectedOffset = offset + duration
    }
    let expected = 2 * Double(samples.count) / 16000
    print(String(format: "共 %d 段，合计 %.2fs（应为 %.2fs），timeline_end_ms=%@", recs.count, total, expected,
                 "\(detail?["timeline_end_ms"] ?? 0)"))
    if abs(total - expected) > 0.5 || recs.count < 4 { ok = false }
    _ = Sidecar.deleteAny(baseURL + "/api/sessions/\(sid)")
    print(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) } ? "删课堂后录音已清理" : "删课堂后录音还在！")
    print(ok ? "OK" : "FAIL")
    return ok ? 0 : 1
}


final class ClassAppleProbe {
    static let shared = ClassAppleProbe()
    private var store: ClassStore?

    func run(wav: String, port: Int) {
        setbuf(stdout, nil)
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: wav), commonFormat: .pcmFormatInt16, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let channel = buffer.int16ChannelData else { print("读不了 wav"); exit(1) }
        let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
        let sidecar = Sidecar()
        sidecar.attachForProbe(port: port)
        let settings = AppSettings()
        settings.engineKind = .apple
        settings.autoDetectLanguage = false
        settings.fixedLanguage = "es-ES"
        settings.saveRecording = true
        settings.newSessionEachStart = true
        let store = ClassStore(sidecar: sidecar, settings: settings)
        store.externalAudio = true
        self.store = store
        store.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            print("开始喂音频 \(samples.count / 16000)s，课堂 \(store.currentSessionId ?? "无")")
            var offset = 0
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
                if offset < samples.count {
                    let end = min(offset + 1600, samples.count)
                    store.feedExternal(Array(samples[offset..<end]))
                    offset = end
                    return
                }
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    store.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        for line in store.lines {
                            print(String(format: "#%d %6.2f–%6.2f  %@", line.id, Double(line.startMs) / 1000,
                                         Double(line.endMs) / 1000, String(line.source.prefix(60))))
                        }
                        print("SID \(store.currentSessionId ?? "")")
                        exit(0)
                    }
                }
            }
        }
    }
}


/// 全局标记的小提示：人在 Zoom / 浏览器 / Notion 里按 ⌃⌥1/2/3，看不到 aula 的窗口，
/// 屏幕顶部冒一下「已标重点 · 那句话」，1.4 秒后淡出。不抢焦点、不挡点击。
final class MarkHUD {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(kind: MarkKind, text: String) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let view = HStack(spacing: 8) {
            Image(systemName: kind.icon).foregroundStyle(kind.color)
            Text(text).lineLimit(1)
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Capsule(style: .continuous).fill(.regularMaterial))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .fixedSize()
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        panel.contentView = hosting
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 14,
                                  width: size.width, height: size.height), display: true)
        }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                panel?.animator().alphaValue = 0
            } completionHandler: { panel?.orderOut(nil) }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}
