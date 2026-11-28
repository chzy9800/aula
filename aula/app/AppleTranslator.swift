import Foundation
import SwiftUI
import Translation
import AppKit

/// Apple 本地翻译（`TranslationSession`）。
///
/// 为什么必须这么绕：`TranslationSession` 只能从 SwiftUI 的 `.translationTask` 修饰符
/// 拿到，没有 AppKit 入口。所以用一个 1×1 的隐藏窗口承载一个空视图，靠它触发
/// `.translationTask` 把 session 递出来，再存起来给普通代码用。
///
/// 语言包：设置里显示 `Translation Language Pack: 西班牙语 to 简体中文 已安装` 才可用
/// （AirTranslate 装过，所以本机现成）。
@available(macOS 15.0, *)
final class AppleTranslator: ObservableObject {

    /// 全局单例：主界面的 hook 和 ClassStore 共用同一个会话
    static let shared = AppleTranslator()

    /// 触发 `.translationTask` 的配置；变化即重新建立会话
    @Published fileprivate var configuration: TranslationSession.Configuration?

    private var session: TranslationSession?
    /// macOS 26+：直接建的会话（不用 SwiftUI hook）。定稿句走高质量，草稿走低延迟。
    /// 实测 es→zh：lowLatency 每句 ~0.1s，highFidelity ~0.3s；首句各有 ~1s 预热。
    private var finalSession: TranslationSession?
    private var draftSession: TranslationSession?
    /// 同一会话串行调用，避免并发 translate 互相打架
    private var finalChain: Task<Void, Never>?
    private var draftBusy = false
    private var draftQueued: (text: String, completion: (String?) -> Void)?
    private var bridgeWindow: NSWindow?
    private var pending: [(text: String, completion: (String?) -> Void)] = []
    private var sourceLang = "es"
    private var targetLang = "zh-Hans"
    /// 诊断用：最近一次耗时与累计计数
    private(set) var lastLatency: TimeInterval = 0
    private(set) var successCount = 0
    private(set) var failureCount = 0
    private(set) var lastError: String = ""

    /// 语言对是否可用（不下载、只查询）
    static func availability(source: String, target: String) async -> Bool {
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: source),
            to: Locale.Language(identifier: target)
        )
        switch status {
        case .installed, .supported:
            return true
        default:
            return false
        }
    }

    /// 建桥：必须在主线程调用，且窗口要"在屏幕上"（哪怕是屏幕外坐标）才会触发修饰符
    func activate(source: String, target: String) {
        sourceLang = source
        targetLang = target
        if #available(macOS 26.0, *) {
            let from = Locale.Language(identifier: source)
            let to = Locale.Language(identifier: target)
            let high = TranslationSession(installedSource: from, target: to, preferredStrategy: .highFidelity)
            // 草稿也用 highFidelity：和定稿同一个模型，草稿译文被定稿替换时措辞基本一致，
            // 只是补全句子，不会整句换说法（lowLatency 快 0.2s，但前后两版差太多，看着在跳）
            let low = TranslationSession(installedSource: from, target: to, preferredStrategy: .highFidelity)
            finalSession = high
            draftSession = low
            AppLog.write("apple-translate: 直接会话已建立（macOS 26）")
            // 预热：第一句不用再等 ~1s
            Task {
                for item in [high, low] {
                    do { _ = try await item.translate("Hola.") } catch {
                        AppLog.write("apple-translate: 预热失败 \(error.localizedDescription)")
                    }
                }
            }
            return
        }
        // 不再自建窗口：实测 .borderless + 高透明度 + 1×1 的窗口不会触发
        // .translationTask（探针 20 秒超时）。必须挂在真正可见的窗口上——
        // 由主界面的 TranslationHook 负责（见 ClassView）。
        if false {
            // 实测：1×1 + alpha 0.01 的窗口**不会**触发 .translationTask（探针 20s 超时）。
            // 换成 200×120 + alpha 0.02 这种"真实尺寸的隐形窗"才正常——
            // 系统似乎按尺寸/面积判断窗口是否"可见"。放在屏幕右上角外沿，不挡内容。
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 120),
                                  styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isOpaque = false
            window.alphaValue = 0.02
            window.ignoresMouseEvents = true
            window.level = .normal
            window.collectionBehavior = [.canJoinAllSpaces, .stationary]
            window.contentView = NSHostingView(rootView: TranslationBridge(translator: self))
            bridgeWindow = window
        }
        bridgeWindow?.orderFrontRegardless()
        // 换语言对就重建会话
        configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: source),
            target: Locale.Language(identifier: target)
        )
    }

    func deactivate() {
        bridgeWindow?.orderOut(nil)
        session = nil
        finalSession = nil
        draftSession = nil
        finalChain = nil
        chunkChain = nil
        draftQueued = nil
        draftBusy = false
        pending.removeAll()
    }

    /// 翻译一句。会话没就绪时排队，就绪后统一放行。
    func translate(_ text: String, completion: @escaping (String?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion(nil); return }
        if let direct = finalSession {
            let previous = finalChain
            finalChain = Task { [weak self] in
                await previous?.value
                await self?.perform(trimmed, session: direct, completion: completion)
            }
            return
        }
        guard let session else {
            pending.append((trimmed, completion))
            // 会话还没到：重新触发一次
            if configuration == nil {
                activate(source: sourceLang, target: targetLang)
            }
            return
        }
        run(trimmed, session: session, completion: completion)
    }

    /// 草稿翻译：只保留最新一条，忙时后来的覆盖排队的，旧的直接丢。
    /// 没有直接会话（老系统）就不翻草稿。
    var supportsDraft: Bool { draftSession != nil }

    func translateDraft(_ text: String, completion: @escaping (String?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let draftSession else { completion(nil); return }
        if draftBusy {
            draftQueued = (trimmed, completion)
            return
        }
        draftBusy = true
        Task { [weak self] in
            let translated = try? await draftSession.translate(trimmed).targetText
            await MainActor.run {
                guard let self else { return }
                completion(translated)
                self.draftBusy = false
                if let next = self.draftQueued {
                    self.draftQueued = nil
                    self.translateDraft(next.text, completion: next.completion)
                }
            }
        }
    }

    /// 草稿分段翻译：在草稿会话上**按顺序**逐段翻（串行链），不丢、不覆盖。
    private var chunkChain: Task<Void, Never>?

    func translateChunk(_ text: String, completion: @escaping (String?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let draftSession else { completion(nil); return }
        let previous = chunkChain
        chunkChain = Task {
            await previous?.value
            let translated = try? await draftSession.translate(trimmed).targetText
            await MainActor.run { completion(translated) }
        }
    }

    private func perform(_ text: String, session: TranslationSession, completion: @escaping (String?) -> Void) async {
        let started = Date()
        do {
            let translated = try await session.translate(text).targetText
            let elapsed = Date().timeIntervalSince(started)
            await MainActor.run {
                self.lastLatency = elapsed
                self.successCount += 1
                AppLog.write(String(format: "apple-translate: %.2fs「%@」→「%@」",
                                    elapsed, String(text.prefix(24)), String(translated.prefix(24))))
                completion(translated.isEmpty ? nil : translated)
            }
        } catch {
            await MainActor.run {
                self.failureCount += 1
                self.lastError = error.localizedDescription
                AppLog.write("apple-translate: 失败 \(error.localizedDescription)")
                completion(nil)
            }
        }
    }

    private func run(_ text: String, session: TranslationSession, completion: @escaping (String?) -> Void) {
        let started = Date()
        Task {
            do {
                let response = try await session.translate(text)
                let translated = response.targetText
                let elapsed = Date().timeIntervalSince(started)
                await MainActor.run {
                    self.lastLatency = elapsed
                    self.successCount += 1
                    AppLog.write(String(format: "apple-translate: %.2fs「%@」→「%@」",
                                        elapsed,
                                        String(text.prefix(24)),
                                        String(translated.prefix(24))))
                    completion(translated.isEmpty ? nil : translated)
                }
            } catch {
                await MainActor.run {
                    self.failureCount += 1
                    self.lastError = error.localizedDescription
                    AppLog.write("apple-translate: 失败 \(error.localizedDescription)")
                    completion(nil)
                }
            }
        }
    }

    func attach(_ session: TranslationSession) {
        self.session = session
        let waiting = pending
        pending.removeAll()
        for item in waiting {
            run(item.text, session: session, completion: item.completion)
        }
    }
}

// MARK: - SwiftUI 桥

/// 挂在主界面上的桥：主界面可见 → .translationTask 一定触发
@available(macOS 15.0, *)
struct TranslationHook: View {
    @ObservedObject var translator: AppleTranslator

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(translator.configuration) { session in
                FileHandle.standardError.write("[hook] translationTask 触发\n".data(using: .utf8)!)
                AppLog.write("apple-translate: 会话已建立")
                translator.attach(session)
            }
    }
}

@available(macOS 15.0, *)
private struct TranslationBridge: View {
    @ObservedObject var translator: AppleTranslator

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(translator.configuration) { session in
                translator.attach(session)
            }
    }
}
