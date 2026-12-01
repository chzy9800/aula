import SwiftUI
import AppKit
import AVFoundation
import Speech

/// 设置窗口的分类状态。与 AirTranslate 的 `SettingsSidebar` 对应。
final class SettingsModel: ObservableObject {

    enum Category: String, CaseIterable, Identifiable {
        case session, transcription, translation, caption, floating, speech, permissions, about

        var id: String { rawValue }

        func title(_ lang: L10n.Lang) -> String {
            switch self {
            case .session: return L10n.t("会话", "Session", lang: lang)
            case .transcription: return L10n.t("转写", "Transcription", lang: lang)
            case .translation: return L10n.t("翻译", "Translation", lang: lang)
            case .caption: return L10n.t("字幕", "Captions", lang: lang)
            case .floating: return L10n.t("浮窗", "Floating", lang: lang)
            case .speech: return L10n.t("语音输出", "Voice", lang: lang)
            case .permissions: return L10n.t("权限", "Permissions", lang: lang)
            case .about: return L10n.t("关于", "About", lang: lang)
            }
        }

        var symbol: String {
            switch self {
            case .session: return "record.circle"
            case .transcription: return "waveform"
            case .translation: return "character.bubble"
            case .caption: return "textformat.size"
            case .floating: return "rectangle.on.rectangle"
            case .speech: return "speaker.wave.2"
            case .permissions: return "lock.shield"
            case .about: return "info.circle"
            }
        }

        /// 页头说明：每页一句，告诉用户这一堆设置到底管什么
        func subtitle(_ lang: L10n.Lang) -> String {
            switch self {
            case .session:
                return L10n.t("会话怎么开始、结束后转录放哪", "How a session starts and where transcripts go", lang: lang)
            case .transcription:
                return L10n.t("断句节奏与单句长度", "Sentence pacing and segment length", lang: lang)
            case .translation:
                return L10n.t("译文从哪里来、术语怎么保", "Where translation comes from and how terms are kept", lang: lang)
            case .caption:
                return L10n.t("字号、配色、对齐——主界面和浮窗共用", "Size, colour, alignment — shared by both windows", lang: lang)
            case .floating:
                return L10n.t("可拖动的浮动字幕窗", "The draggable floating caption window", lang: lang)
            case .speech:
                return L10n.t("把译文读出来", "Speak translated captions aloud", lang: lang)
            case .permissions:
                return L10n.t("三项系统权限，缺哪个这里能看到", "Three system permissions and their live status", lang: lang)
            case .about:
                return L10n.t("版本与安装位置", "Version and install location", lang: lang)
            }
        }
    }

    @Published var category: Category = .session
    /// 正在等待系统授权弹窗——按钮据此显示"等待授权…"
    @Published var requestingSpeechAuth = false
}

// MARK: - 设置窗口

struct SettingsView: View {

    @ObservedObject var model: SettingsModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var style: CaptionStyle
    @ObservedObject var classStore: ClassStore
    @ObservedObject var modelStore: ModelStore
    @ObservedObject var providerStore: ProviderStore

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider().opacity(0.4)
            VStack(alignment: .leading, spacing: 0) {
                pageHeader
                if classStore.phase == .listening || classStore.phase == .starting {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 10))
                        Text("正在听课：转写与翻译设置将在停止后生效")
                            .font(.system(size: 10.5))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                }
                Divider().opacity(0.25)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        page
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(width: 760, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsModel.Category.allCases) { category in
                Button {
                    model.category = category
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: category.symbol)
                            .font(.system(size: 12))
                            .frame(width: 16)
                        Text(category.title(settings.uiLanguage)).font(.system(size: 12.5))
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(model.category == category ? Theme.teal.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.category == category ? Theme.teal : Color.primary)
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 168)
    }

    private var pageHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.category.title(settings.uiLanguage)).font(.system(size: 15, weight: .semibold))
            Text(model.category.subtitle(settings.uiLanguage))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 各页

    @ViewBuilder
    private var page: some View {
        switch model.category {
        case .session: sessionPage
        case .transcription: transcriptionPage
        case .translation: translationPage
        case .caption: captionPage
        case .floating: floatingPage
        case .speech: speechPage
        case .permissions: permissionsPage
        case .about: aboutPage
        }
    }

    private var sessionPage: some View {
        Group {
            settingRow("每次开始新建课堂") {
                Toggle("", isOn: $settings.newSessionEachStart).labelsHidden()
            }
            hint(settings.newSessionEachStart
                 ? "每次按开始都新建一节课，历史留在转录库里。"
                 : "续用上一次的课堂，新句子接着往那节课里写。")
            settingRow("结束后保存转录") {
                Toggle("", isOn: $settings.saveTranscripts).labelsHidden()
            }
            hint("关闭后只做实时显示，不写入数据库（听课记录也就无从生成）。")
            divider
            keyValue("当前课堂", classStore.sessionTitle.isEmpty ? "未开始" : classStore.sessionTitle)
            keyValue("服务", classStore.serviceStatus)
        }
    }

    private var transcriptionPage: some View {
        Group {
            settingRow("识别引擎") {
                Picker("", selection: $settings.engineKind) {
                    ForEach(AppSettings.EngineKind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
            }
            hint(settings.engineKind.note)
            if settings.engineKind == .whisper {
                settingRow("whisper 模型") {
                    Picker("", selection: $settings.whisperModel) {
                        ForEach(AppSettings.WhisperModel.allCases) { model in
                            Text(model.label).tag(model)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 320)
                }
                hint(settings.whisperModel.note)
                hint("改完要「重启服务」才生效。")
            }
            if settings.engineKind == .apple {
                settingRow("自动识别语言") {
                    Toggle("", isOn: $settings.autoDetectLanguage).labelsHidden()
                }
                if settings.autoDetectLanguage {
                    hint("同时听 \(settings.listeningLanguages.map(\.name).joined(separator: "、"))，"
                         + "按讲话内容自动切换（换语言后约 4 秒跟上），译文也跟着换。"
                         + "候选语言在上课窗口顶部的语言菜单里勾选，最多 \(SpokenLanguage.maxCandidates) 种，越少越准。")
                    settingRow("认出后只听这一种") {
                        Toggle("", isOn: $settings.lockDetectedLanguage).labelsHidden()
                    }
                    hint("开头几秒同时听，认准是哪种语言后关掉其它识别器，和固定一种一样省电。"
                         + "老师换了语言会自己重新识别（大约慢几秒），也可以在语言菜单里点「重新识别语言」。")
                } else {
                    settingRow("识别语言") {
                        Picker("", selection: $settings.fixedLanguage) {
                            ForEach(SpokenLanguage.all) { language in
                                Text(language.name).tag(language.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                    }
                    hint("只听这一种语言。讲中文时只显示原文，不翻译。")
                }
            }
            settingRow("保存课堂录音") {
                Toggle("", isOn: $settings.saveRecording).labelsHidden()
            }
            hint("录音只存在这台 Mac 上（约每小时 20 MB）。课后在转录库里点任意一句的时间，就从那里回放；"
                 + "关掉后时间点照样记，只是没有声音可听。删课堂时录音一起删。")
            divider
            // 模型与语言包状态：**不随引擎选择隐藏**——用户切到 Apple 后
            // 也需要知道 whisper 模型下没下、Apple 语言包缺不缺。
            Text("本地资源")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            modelStatusList
            // 语言包状态**也始终显示**——用户可能在两个引擎之间来回切，
            // 切到 whisper 时同样需要知道 Apple 语言包缺不缺（决定要不要试那条路）。
            appleAssetRow
            Button("重新检查") { modelStore.refresh() }
                .controlSize(.mini)
            divider
            settingRow("转写速度") {
                Picker("", selection: $settings.transcriptionSpeed) {
                    ForEach(AppSettings.TranscriptionSpeed.allCases) { speed in
                        Text(speed.label).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            hint(settings.transcriptionSpeed.note)
            divider
            sliderRow("段落静音阈值", value: $settings.paragraphSilenceMs, range: 300...2000, unit: "ms",
                      note: "停顿多久算一句说完了。小=切得碎、上屏快；大=句子完整、等待久。")
            sliderRow("最短语音", value: $settings.minSpeechMs, range: 150...800, unit: "ms",
                      note: "短于这个长度不算一句，用来滤掉咳嗽、翻页这类杂音。")
            sliderRow("单句上限", value: $settings.maxSegmentMs, range: 5000...30000, unit: "ms",
                      note: "一口气说太久时强制断开，避免一句话等到下课。")
            hint("改动在下次「开始听课」时生效。")
        }
    }

    /// 模型下载状态：没这块用户切到 turbo 只会看到"点开始没反应"
    private var modelStatusList: some View {
        VStack(spacing: 6) {
            ForEach(modelStore.models) { info in
                HStack(spacing: 8) {
                    Text(info.label)
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 54, alignment: .leading)

                    if info.downloaded {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.green)
                    } else if info.actualMB > 0 {
                        ProgressView(value: info.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 90)
                    } else {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    Text(info.statusText)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)

                    if info.active {
                        Text("当前")
                            .font(.system(size: 9))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Theme.teal.opacity(0.18)))
                            .foregroundStyle(Theme.teal)
                    }

                    Spacer()

                    if !info.downloaded && info.actualMB == 0 {
                        Button("下载") { modelStore.download(info.name) }
                            .controlSize(.mini)
                    }
                }
            }
            if !modelStore.error.isEmpty {
                Text(modelStore.error)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
        .onAppear { modelStore.refresh() }
    }

    /// Apple 语音：授权与语言包**分开显示**。
    /// 之前合成一条判断，未授权时直接显示"先授权"，用户就永远看不到语言包到底下没下。
    private var appleAssetRow: some View {
        let authorized = AppleSpeech.authorizationStatus() == .authorized
        let installed = AppleSpeech.assetInstalled(locale: "es-ES")
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: authorized ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(authorized ? Color.green : Color.orange)
                Text(authorized ? "语音识别授权：已授权" : "语音识别授权：未授权（要用 Apple 引擎先去「权限」页授权）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: assetSymbol(installed))
                    .font(.system(size: 11))
                    .foregroundStyle(assetColor(installed))
                Text(assetText(installed))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
        }
        .padding(.vertical, 3)
    }

    private func assetSymbol(_ installed: Bool?) -> String {
        guard let installed else { return "xmark.circle" }
        return installed ? "checkmark.circle.fill" : "arrow.down.circle"
    }

    private func assetColor(_ installed: Bool?) -> Color {
        guard let installed else { return .red }
        return installed ? .green : .orange
    }

    private func assetText(_ installed: Bool?) -> String {
        guard let installed else { return "识别语言包 es-ES：本机不支持该语言" }
        if installed { return "识别语言包 es-ES：已下载（可离线识别）" }
        return "识别语言包 es-ES：未下载。系统设置 → 通用 → 语言与地区 → 添加「西班牙语」，下载完成后重开 app"
    }

    private var translationPage: some View {
        Group {
            settingRow("输出模式") {
                Picker("", selection: $settings.outputMode) {
                    ForEach(AppSettings.OutputMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
            }
            hint(settings.outputMode.note)
            divider
            settingRow("翻译优先级") {
                Picker("", selection: $settings.translationPriority) {
                    ForEach(AppSettings.TranslationPriority.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
            hint(settings.translationPriority.note)
            divider
            settingRow("翻译引擎") {
                Picker("", selection: $settings.translationEngine) {
                    ForEach(AppSettings.TranslationEngine.allCases) { engine in
                        Text(engine.label).tag(engine)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
            }
            hint(settings.translationEngine.note)
            if settings.translationEngine == .apple {
                settingRow("大模型精修") {
                    Toggle("", isOn: $settings.llmRefine).labelsHidden()
                }
                hint(settings.llmRefine
                     ? "Apple 译文先出（约 0.3 秒），服务端大模型随后精修专业术语与上下文（约 2 秒后替换，绿点表示已精修）。译文会变一次。"
                     : "默认：字幕出来就直接翻译，译文出来后不再变。专业术语可能不如精修准。主界面翻译菜单里也能开关。")
            }
            if settings.translationEngine == .server && !providerStore.providers.isEmpty {
                settingRow("翻译服务商") {
                    Picker("", selection: Binding(
                        get: { providerStore.currentProvider },
                        set: { providerStore.select(provider: $0) }
                    )) {
                        ForEach(providerStore.providers) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 280)
                }
                settingRow("翻译模型") {
                    Picker("", selection: Binding(
                        get: { providerStore.currentModel },
                        set: { providerStore.selectModel($0) }
                    )) {
                        ForEach(providerStore.modelsForCurrent, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 280)
                }
                if let current = providerStore.current {
                    hint("当前：\(current.label) · \(providerStore.currentModel)。切换后立即生效，不用重启。"
                         + (current.freeNote.isEmpty ? "" : "（\(current.freeNote)）"))
                }
                if !providerStore.error.isEmpty {
                    Text(providerStore.error)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                if providerStore.providers.isEmpty {
                    // 拉不到就只显示一句提示，不画空下拉框——空框看着像功能坏了
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(providerStore.error.isEmpty
                             ? "正在读取服务商列表…（服务启动后自动出现）"
                             : "服务未就绪，启动后这里会出现服务商与模型选择")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .onAppear { providerStore.refresh() }
                }
            }
            divider
            settingRow("译文语气") {
                Picker("", selection: $settings.toneStyle) {
                    ForEach(AppSettings.ToneStyle.allCases) { tone in
                        Text(tone.label).tag(tone)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }
            hint(settings.toneStyle.note)
            divider
            keyValue("翻译方式", "大模型流式翻译（逐字上屏）")
            keyValue("当前模型", classStore.asrLabel.isEmpty ? "未连接" : classStore.asrLabel)
            hint("译文只有一个来源，逐字长出来，不会整句替换——这是为了避免屏幕上反复闪。")
            divider
            Text("术语越准，译文越稳。术语表来自服务端配置；同一节课内同一术语不会换译法。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            hint("想改服务商/密钥：菜单 → 打开服务日志 里能看到当前生效的配置；改法见 docs/providers.md。")
        }
    }

    private var captionPage: some View {
        Group {
            Text("预设").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(CaptionStyle.presets) { preset in
                    Button {
                        style.apply(preset: preset)
                    } label: {
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color(hex: preset.textHex))
                                .frame(width: 22, height: 22)
                                .overlay(RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(Color.primary.opacity(0.15)))
                            Text(preset.shortName)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(style.activePresetID == preset.id
                                  ? Theme.teal.opacity(0.15) : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .help(preset.name)
                }
            }
            divider
            sliderRow("译文字号", value: $style.fontSize, range: 11...30, unit: "pt", note: nil)
            sliderRow("原文字号", value: $style.sourceFontSize, range: 9...20, unit: "pt", note: nil)
            hexRow("译文颜色", hex: $style.textHex)
            hexRow("原文颜色", hex: $style.sourceHex)
            settingRow("对齐") {
                Picker("", selection: $style.alignment) {
                    ForEach(CaptionStyle.TextAlignmentOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)
            }
            settingRow("文字描边") {
                Toggle("", isOn: $style.outline).labelsHidden()
            }
            hint("亮背景（幻灯片、白底 PDF）上开描边更清楚。")
            settingRow("滚动边缘渐隐") {
                Toggle("", isOn: $style.fadeMask).labelsHidden()
            }
        }
    }

    private var floatingPage: some View {
        Group {
            sliderRow("浮窗字号缩放", value: $style.floatingFontScale, range: 0.7...2.0, unit: "×",
                      note: "相对字幕字号。投屏演示时可以调大。")
            sliderRow("浮窗不透明度", value: $style.floatingOpacity, range: 0.3...1.0, unit: "", note: nil)
            sliderRow("保留句数", value: Binding(
                get: { Double(style.floatingKeepLines) },
                set: { style.floatingKeepLines = Int($0) }
            ), range: 1...6, unit: "句", note: "浮窗只留最近几句，太多会挡住画面。")
            divider
            Text("拖动浮窗任意位置可移动，右下角可缩放。位置和尺寸会自动记住。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            hint("菜单 → 浮窗 → 重置位置与尺寸 可以把窗口拉回右上角默认大小。")
        }
    }

    private var speechPage: some View {
        Group {
            settingRow("朗读译文") {
                Toggle("", isOn: $settings.speechEnabled).labelsHidden()
            }
            hint("只在译文定稿后朗读。逐字朗读会把一句话读成几十段碎片。")
            if settings.speechEnabled {
                settingRow("音色") {
                    Picker("", selection: $settings.speechVoiceID) {
                        Text("系统默认（中文）").tag("")
                        ForEach(SpeechOutput.availableVoices(), id: \.id) { voice in
                            Text("\(voice.name) · \(voice.lang)").tag(voice.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
                sliderRow("音量", value: $settings.speechVolume, range: 0...1, unit: "", note: nil)
                sliderRow("语速", value: $settings.speechRate, range: 0.3...1.2, unit: "×", note: nil)
                Button("试听一句") {
                    classStore.speech.speak("这是译文朗读的音色与语速示例。", settings: settings)
                }
                .controlSize(.small)
            } else {
                hint("打开后可以调音色、音量与语速。")
            }
        }
    }

    private var permissionsPage: some View {
        Group {
            permissionRow("麦克风",
                          granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          detail: "用麦克风听课时需要",
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            permissionRow("屏幕录制",
                          granted: SystemAudioSource.hasPermission(),
                          detail: "抓系统声音（网课）时必需。授权后需重启 app 才真正放行",
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            let speechStatus = SFSpeechRecognizer.authorizationStatus()
            let speechGranted = speechStatus == .authorized
            permissionRow("语音识别",
                          granted: speechGranted,
                          detail: speechGranted
                            ? "已授权（raw 3）。Apple 语音引擎可用"
                            : "未授权（raw \(speechStatus.rawValue)：0=没问过 1=受限 2=拒绝）。点右侧按钮会弹系统窗",
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition",
                          actionTitle: model.requestingSpeechAuth ? "等待授权…" : (speechStatus == .notDetermined ? "请求授权" : "系统设置"),
                          onAction: speechStatus == .notDetermined ? {
                              // 先让 SwiftUI 把"正在请求…"画出来，再进阻塞等待，
                              // 否则用户看到的是点了没反应
                              model.requestingSpeechAuth = true
                              DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                  _ = AppleSpeech.requestAuthorization()
                                  model.requestingSpeechAuth = false
                              }
                          } : nil)
            divider
            hint("权限记在发起进程上。命令行跑出来的「已授权」不代表 app 已授权。")
            Button("重新检查") { model.objectWillChange.send() }
                .controlSize(.small)
        }
    }

    private var aboutPage: some View {
        Group {
            settingRow(L10n.t("界面语言", "Interface language", lang: settings.uiLanguage)) {
                Picker("", selection: $settings.uiLanguage) {
                    ForEach(L10n.Lang.allCases) { lang in
                        Text(lang.label).tag(lang)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
            }
            hint(L10n.t("目前覆盖设置界面与主要按钮；主界面的实时状态文案仍是中文。",
                        "Covers the settings window and main buttons. Live status text stays in Chinese for now.",
                        lang: settings.uiLanguage))
            divider
            keyValue("版本", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.8.0")
            keyValue("应用路径", Bundle.main.bundlePath)
            keyValue("日志", AppLog.fileURL.path)
            divider
            Text("上课：⌥⌘R 开始/停止 · ⌘1 重点 · ⌘2 没听懂 · ⌘3 考点 · ⌘J 笔记栏（别的应用里 ⌃⌥1/2/3）")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 控件工厂

    private var divider: some View {
        Divider().opacity(0.25).padding(.vertical, 2)
    }

    private func settingRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            content()
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, unit: String, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Text(unit.isEmpty
                     ? String(format: "%.2f", value.wrappedValue)
                     : String(format: "%.0f%@", value.wrappedValue, unit))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
            if let note {
                Text(note).font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
    }

    private func hexRow(_ title: String, hex: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12))
            Spacer()
            RoundedRectangle(cornerRadius: 4)
                .fill(hex.wrappedValue.isEmpty ? Color.primary.opacity(0.15) : Color(hex: hex.wrappedValue))
                .frame(width: 18, height: 18)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.15)))
            TextField("自动", text: hex)
                .textFieldStyle(.roundedBorder)
                .frame(width: 92)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func keyValue(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11.5))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)    // tertiary 在浅色背景上几乎看不清
            .fixedSize(horizontal: false, vertical: true)
    }

    private func permissionRow(_ title: String, granted: Bool,
                               detail: String, settingsURL: String,
                               actionTitle: String = "系统设置",
                               onAction: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
                .font(.system(size: 13))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer()
            Button(actionTitle) {
                if let onAction {
                    onAction()
                } else if let url = URL(string: settingsURL) {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
    }
}
