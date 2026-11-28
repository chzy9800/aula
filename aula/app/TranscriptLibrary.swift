import SwiftUI
import AppKit

/// 转录库：已保存的课堂列表。对应 AirTranslate 的 Transcript Library。
///
/// 数据直接读服务端 `/api/sessions`，不在 Swift 侧另存一份——库的真相只有一个地方。
final class TranscriptLibraryStore: ObservableObject {

    struct SavedSession: Identifiable, Equatable {
        let id: String
        let title: String
        let createdAt: String
        let utterances: Int
    }

    @Published private(set) var sessions: [SavedSession] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String = ""
    @Published var selected: String? {
        didSet { if selected != oldValue { loadDetail() } }
    }
    /// 右侧详情：选中课堂的逐句双语
    struct DetailLine: Identifiable {
        let id: Int
        let source: String
        let target: String
    }
    @Published private(set) var detail: [DetailLine] = []
    @Published private(set) var detailLoading = false
    @Published private(set) var importing = false
    @Published private(set) var importStatus = ""

    private let baseURL: () -> String

    init(baseURL: @escaping () -> String) {
        self.baseURL = baseURL
    }

    func reload() {
        loading = true
        error = ""
        let url = baseURL() + "/api/sessions"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let raw = Sidecar.getAny(url)
            var parsed: [SavedSession] = []
            var failure = ""
            if let items = raw as? [[String: Any]] {
                parsed = items.compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return SavedSession(
                        id: id,
                        title: (item["title"] as? String) ?? "未命名课堂",
                        createdAt: (item["created_at"] as? String) ?? "",
                        utterances: (item["utterance_count"] as? Int) ?? 0
                    )
                }
            } else {
                failure = "读不到课堂列表：服务可能还没就绪。看「打开服务日志」确认"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.sessions = parsed
                self.error = failure
                self.loading = false
                if self.selected == nil || !parsed.contains(where: { $0.id == self.selected }) {
                    self.selected = parsed.first?.id
                } else {
                    self.loadDetail()
                }
            }
        }
    }

    var selectedSession: SavedSession? { sessions.first { $0.id == selected } }

    func loadDetail() {
        guard let id = selected else { detail = []; return }
        detailLoading = true
        let url = baseURL() + "/api/sessions/\(id)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let raw = Sidecar.getAny(url) as? [String: Any]
            let items = (raw?["utterances"] as? [[String: Any]]) ?? []
            let lines = items.enumerated().map { index, item in
                DetailLine(id: (item["seq"] as? Int) ?? index,
                           source: (item["source"] as? String) ?? "",
                           target: (item["target"] as? String) ?? "")
            }
            DispatchQueue.main.async {
                guard let self, self.selected == id else { return }   // 用户已经点了别的
                self.detail = lines
                self.detailLoading = false
            }
        }
    }

    /// 导入本地音频：整文件转写 + 逐段翻译，完成后自动出现在库里。
    /// 同步接口，10 分钟音频约 3 分钟——必须给足超时并显示进度。
    func importFile(path: String, title: String) {
        runImport(payload: ["path": path, "title": title, "translate": true],
                  label: title)
    }

    func importURL(_ url: String) {
        runImport(payload: ["url": url, "translate": true], label: url)
    }

    private func runImport(payload: [String: Any], label: String) {
        guard !importing else { return }
        importing = true
        importStatus = "正在转写「\(label)」…长音频可能要几分钟"
        let url = baseURL() + "/api/transcribe-file"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Sidecar.post(url, payload: payload, timeout: 1800)
            DispatchQueue.main.async {
                guard let self else { return }
                self.importing = false
                if let sid = result?["session_id"] as? String {
                    self.importStatus = ""
                    self.selected = sid
                    self.reload()
                } else {
                    self.importStatus = "导入失败：确认文件里有人声、格式常见（mp3/m4a/wav/mp4），或服务日志里有具体原因"
                }
            }
        }
    }

    /// 删除前用系统确认框问一次：之前点一下就删，误触就没了
    func confirmDelete(_ session: SavedSession) {
        let alert = NSAlert()
        alert.messageText = "删除「\(session.title)」？"
        alert.informativeText = "这节课的 \(session.utterances) 句转写和译文会被永久删除，不能恢复。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if selected == session.id {
            let index = sessions.firstIndex(of: session) ?? 0
            let rest = sessions.filter { $0.id != session.id }
            selected = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
        }
        delete(session.id)
    }

    func delete(_ id: String) {
        let url = baseURL() + "/api/sessions/\(id)"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = Sidecar.deleteAny(url)
            DispatchQueue.main.async { self?.reload() }
        }
    }

    /// 导出成 Markdown 并让用户选保存位置
    func export(_ session: SavedSession) {
        let url = baseURL() + "/api/sessions/\(session.id)/export?transcript=1"
        DispatchQueue.global(qos: .userInitiated).async {
            guard let text = Sidecar.getString(url), !text.isEmpty else { return }
            DispatchQueue.main.async {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.plainText]
                let safeTitle = session.title.replacingOccurrences(of: "/", with: "-")
                panel.nameFieldStringValue = "\(safeTitle).md"
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let target = panel.url {
                    try? text.write(to: target, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    /// 在应用内继续这节课（把它的句子载回上课界面）
    func resume(_ session: SavedSession, into store: ClassStore) {
        store.resume(sessionID: session.id, title: session.title)
    }
}

// MARK: - 视图

/// 左边课堂列表（系统原生列表：方向键切换、⌫ 删除、双击或回车继续），右边整节双语。
struct TranscriptLibraryView: View {

    @ObservedObject var model: TranscriptLibraryStore
    @ObservedObject var classStore: ClassStore
    var onOpenClass: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            header
            if !model.importStatus.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 10))
                    Text(model.importStatus).font(.system(size: 11))
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
            Divider().opacity(0.3)
            content
        }
        .animation(Motion.swap, value: model.importStatus.isEmpty)
        .frame(minWidth: 760, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { model.reload() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("转录库").font(.system(size: 15, weight: .semibold))
                Text("每节课结束后自动存档 · 双击或回车继续那节课")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.loading || model.importing { ProgressView().controlSize(.small) }
            Button("导入音频…") { pickAudioFile() }
                .controlSize(.small)
                .disabled(model.importing)
            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help("刷新（⌘R）")
            .keyboardShortcut("r", modifiers: .command)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        if !model.error.isEmpty {
            VStack(spacing: 8) {
                Text(model.error)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .multilineTextAlignment(.center)
                Button("重试") { model.reload() }.controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.sessions.isEmpty && !model.loading {
            VStack(spacing: 10) {
                Image(systemName: "tray.full")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Theme.teal.opacity(0.6))
                Text("还没有保存过课堂").font(.system(size: 14, weight: .medium))
                Text("按 ⌥⌘R 听一节课，或点「导入音频…」把录音文件转成课堂。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 0) {
                sessionList
                    .frame(width: 250)
                Divider().opacity(0.4)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: 左：课堂列表

    private var sessionList: some View {
        List(selection: $model.selected) {
            ForEach(model.sessions) { session in
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Text("\(session.utterances) 句")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
                .tag(session.id)
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let session = model.sessions.first(where: { $0.id == id }) {
                Button("继续这节课") { resume(session) }
                Button("导出 Markdown…") { model.export(session) }
                Divider()
                Button("删除…") { model.confirmDelete(session) }
            }
        } primaryAction: { ids in
            // 双击 / 回车：继续这节课
            if let id = ids.first, let session = model.sessions.first(where: { $0.id == id }) {
                resume(session)
            }
        }
        .onDeleteCommand {
            if let session = model.selectedSession { model.confirmDelete(session) }
        }
    }

    // MARK: 右：整节双语

    @ViewBuilder
    private var detail: some View {
        if let session = model.selectedSession {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.title).font(.system(size: 14, weight: .semibold))
                        Text("\(session.utterances) 句")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("导出…") { model.export(session) }
                        .controlSize(.small)
                    Button {
                        resume(session)
                    } label: {
                        Text("继续这节课").font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(PillButtonStyle(fill: Theme.teal, horizontal: 12, vertical: 5))
                    .help("把这节课载回上课界面接着听（双击列表也行）")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider().opacity(0.3)
                if model.detailLoading && model.detail.isEmpty {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.detail.isEmpty {
                    Text("这节课没有内容")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(model.detail) { line in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(line.source)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                    if !line.target.isEmpty {
                                        Text(line.target)
                                            .font(.system(size: 14, weight: .medium))
                                    }
                                }
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 16)
                    }
                    .id(session.id)            // 换课时滚回顶部
                    .transition(.opacity)
                }
            }
            .animation(Motion.swap, value: model.selected)
        } else {
            Text("选一节课查看转写")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func resume(_ session: TranscriptLibraryStore.SavedSession) {
        model.resume(session, into: classStore)
        onOpenClass()
    }

    /// 选一个音频文件交给服务端转写。支持 mp3/m4a/wav/mp4。
    private func pickAudioFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.importFile(path: url.path, title: url.deletingPathExtension().lastPathComponent)
    }
}
