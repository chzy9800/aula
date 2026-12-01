import SwiftUI
import AppKit

/// 课上标记的种类。和服务端 marks.kind 一一对应。
enum MarkKind: String, CaseIterable, Identifiable {
    case important, confused, exam, note
    var id: String { rawValue }

    var label: String {
        switch self {
        case .important: return "重点"
        case .confused: return "没听懂"
        case .exam: return "考点"
        case .note: return "笔记"
        }
    }

    var icon: String {
        switch self {
        case .important: return "star.fill"
        case .confused: return "questionmark.circle.fill"
        case .exam: return "flag.fill"
        case .note: return "note.text"
        }
    }

    var color: Color {
        switch self {
        case .important: return Color(nsColor: .systemOrange)
        case .confused: return Color(nsColor: .systemPurple)
        case .exam: return Color(nsColor: .systemRed)
        case .note: return Theme.teal
        }
    }

    /// 上课界面 ⌘1/⌘2/⌘3，听课时全局 ⌃⌥1/⌃⌥2/⌃⌥3
    var shortcut: Character? {
        switch self {
        case .important: return "1"
        case .confused: return "2"
        case .exam: return "3"
        case .note: return nil
        }
    }

    static let flags: [MarkKind] = [.important, .confused, .exam]
}

/// 一条标记或随堂笔记。id 是服务端的；还没存上时为负数占位。
struct ClassMark: Identifiable, Equatable {
    var id: Int
    var seq: Int?
    var kind: MarkKind
    var text: String
    var atMs: Int

    init(id: Int, seq: Int?, kind: MarkKind, text: String, atMs: Int) {
        self.id = id
        self.seq = seq
        self.kind = kind
        self.text = text
        self.atMs = atMs
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int,
              let kind = MarkKind(rawValue: json["kind"] as? String ?? "") else { return nil }
        self.init(id: id, seq: json["seq"] as? Int, kind: kind,
                  text: json["text"] as? String ?? "", atMs: json["at_ms"] as? Int ?? 0)
    }
}

enum Timecode {
    /// 03:41 / 1:02:03
    static func label(_ ms: Int) -> String {
        let seconds = max(0, ms) / 1000
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

/// 句子旁的小标记：彩色圆底图标
struct MarkBadge: View {
    var kind: MarkKind
    var size: CGFloat = 10

    var body: some View {
        Image(systemName: kind.icon)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(kind.color)
            .help(kind.label)
            .transition(.scale(scale: 0.4).combined(with: .opacity))
    }
}

/// 悬停一句时出现的三个标记按钮
struct MarkToggleRow: View {
    var active: Set<MarkKind>
    var toggle: (MarkKind) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MarkKind.flags) { kind in
                Button {
                    toggle(kind)
                } label: {
                    Image(systemName: kind.icon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(active.contains(kind) ? kind.color : Color.secondary.opacity(0.7))
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(QuietButtonStyle())
                .help(active.contains(kind) ? "取消「\(kind.label)」" : "标为「\(kind.label)」（⌘\(kind.shortcut.map(String.init) ?? "")）")
            }
        }
        .padding(.horizontal, 3)
        .background(Capsule(style: .continuous).fill(.regularMaterial))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

/// 上课窗口右侧的笔记栏：边听边记。
///
/// 和 Glean / Notability 一样的思路：笔记不是一篇独立的文档，而是**钉在课堂时间轴上**的一条条——
/// 每条记下当时老师讲到哪一句、录音的第几秒。课后点一下就回到那里听。
struct NotesPanel: View {
    @ObservedObject var store: ClassStore

    private var sorted: [ClassMark] { store.marks.sorted { ($0.atMs, $0.id) < ($1.atMs, $1.id) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            if store.marks.isEmpty {
                empty
            } else {
                list
            }
            Divider().opacity(0.4)
            composer
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("随堂笔记").font(.system(size: 13, weight: .semibold))
                Text(summary)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .crossfadeText(summary)
            }
            Spacer()
            Text("\(store.lines.count) 句")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .numericTransition(store.lines.count)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var summary: String {
        let counts = MarkKind.allCases.compactMap { kind -> String? in
            let n = store.marks.filter { $0.kind == kind }.count
            return n > 0 ? "\(kind.label) \(n)" : nil
        }
        return counts.isEmpty ? "⌘1 重点 · ⌘2 没懂 · ⌘3 考点" : counts.joined(separator: " · ")
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("边听边记").font(.system(size: 12.5, weight: .medium))
            VStack(alignment: .leading, spacing: 7) {
                tip("star.fill", MarkKind.important.color, "⌘1 把刚说的那句标成重点")
                tip("questionmark.circle.fill", MarkKind.confused.color, "⌘2 没听懂——课后 AI 会专门讲这句")
                tip("flag.fill", MarkKind.exam.color, "⌘3 老师说要考")
                tip("cursorarrow", .secondary, "往上翻看旧句时，鼠标停在哪句就标哪句")
                tip("keyboard", .secondary, "听课时在别的应用里按 ⌃⌥1 / ⌃⌥2 / ⌃⌥3，屏幕顶部会提示")
                tip("pencil", Theme.teal, "下面输入框记一笔，自动钉在当前时间")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func tip(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(color)
                .frame(width: 14)
            Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(sorted) { mark in
                        row(mark).id(mark.id)
                            .transition(Motion.reduced ? .opacity : .opacity.combined(with: .offset(y: 6)))
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
            }
            .onChange(of: store.marks.count) { _ in
                if let last = sorted.last?.id {
                    withAnimation(Motion.ifAllowed(.easeOut(duration: 0.2))) { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }

    private func row(_ mark: ClassMark) -> some View {
        let line = mark.seq.flatMap { seq in store.lines.first { $0.id == seq } }
        let quote = line.map { $0.target.isEmpty ? $0.source : $0.target } ?? ""
        return Button {
            if let seq = mark.seq { store.reveal(seq: seq) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: mark.kind.icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(mark.kind.color)
                    .frame(width: 13)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(Timecode.label(mark.atMs))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                        if mark.kind != .note {
                            Text(mark.kind.label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(mark.kind.color)
                        }
                    }
                    if mark.kind == .note {
                        Text(mark.text)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !quote.isEmpty {
                        Text(quote)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(mark.kind == .note ? 1 : 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(NoteRowStyle())
        .help(mark.seq == nil ? "" : "跳到这一句")
        .contextMenu {
            if mark.kind == .note { Button("复制") { Clipboard.copy(mark.text) } }
            Button("删除", role: .destructive) { store.deleteMark(mark) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("记一笔，回车保存", text: $store.noteDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...5)
                .onSubmit { store.addNote() }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10)))
            Text(anchorHint)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(12)
    }

    private var anchorHint: String {
        guard store.currentSessionId != nil else { return "开始听课后可以记笔记" }
        if let last = store.lines.last {
            let live = store.phase == .listening
            return "会钉在\(live ? "现在" : "") 第 \(last.id) 句 · ⌥↩ 换行"
        }
        return "⌥↩ 换行"
    }
}

/// 笔记行：悬停出浅底，按下更深
struct NoteRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        NoteRowBody(configuration: configuration)
    }

    private struct NoteRowBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.10 : 0))
                )
                .onHover { inside in
                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
        }
    }
}
