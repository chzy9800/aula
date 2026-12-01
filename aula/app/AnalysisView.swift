import SwiftUI
import AppKit

/// 「AI 分析」页：重点 / 考点 / 难点 / 没听懂 / 记忆点 / 术语 / 抽认卡 / 自测 / 作业。
///
/// 每条结论后面都有时间引用（▶ 03:41）：点一下滚到原句、从那里播录音——
/// 分析不是一篇脱离原文的总结，是一份能"点回去核对"的复习单。
struct AnalysisPane: View {
    @ObservedObject var review: ReviewStore
    let title: String

    var body: some View {
        switch review.analysisState {
        case .none:
            intro
        case .running(let progress):
            running(progress)
        case .failed(let message):
            if review.analysis.keyPoints.isEmpty && review.analysis.overview.isEmpty {
                failed(message)
            } else {
                content(error: message)
            }
        case .done:
            content(error: nil)
        }
    }

    // MARK: 状态

    private var intro: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.teal)
            Text("AI 课堂分析").font(.system(size: 18, weight: .semibold))
            VStack(alignment: .leading, spacing: 8) {
                feature("star.fill", MarkKind.important.color, "重点", "按核心 / 重要 / 了解分级，保持课堂顺序")
                feature("flag.fill", MarkKind.exam.color, "考点", "标明依据：老师说会考、老师强调、你标的，还是 AI 推测")
                feature("bolt.fill", Color(nsColor: .systemPink), "难点", "难在哪 + 用中文重新讲一遍")
                feature("questionmark.circle.fill", MarkKind.confused.color, "没听懂", "你按 ⌘2 标的每一句，都单独解答")
                feature("brain.head.profile", Color(nsColor: .systemIndigo), "记忆点", "定义、分类、公式、年份，附记忆方法")
                feature("rectangle.on.rectangle.angled", Theme.teal, "抽认卡 · 自测题", "可导出到 Anki")
            }
            .frame(maxWidth: 420, alignment: .leading)
            Button {
                review.startAnalysis()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").font(.system(size: 11, weight: .bold))
                    Text("开始分析").font(.system(size: 13, weight: .semibold))
                }
            }
            .buttonStyle(PillButtonStyle(fill: Theme.teal, horizontal: 20, vertical: 9))
            .disabled(review.lines.isEmpty)
            Text("先按规则扫出老师的考试提示、强调、定义和列举，再交给大模型整理；每条结论都能点回原句。\n一节 90 分钟的课大约一两分钟。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func feature(_ icon: String, _ color: Color, _ name: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).frame(width: 16)
            Text(name).font(.system(size: 12.5, weight: .semibold)).frame(width: 92, alignment: .leading)
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private func running(_ progress: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text("正在分析这节课").font(.system(size: 14, weight: .medium))
            Text(progress)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .crossfadeText(progress)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 26, weight: .light))
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text("分析没成功").font(.system(size: 14, weight: .medium))
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .textSelection(.enabled)
            Text(Self.advice(for: message))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("重试") { review.startAnalysis() }.controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 把原始错误翻成学生看得懂、知道怎么办的话
    static func advice(for message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("无法连接") || lower.contains("connection") || lower.contains("上游不可用")
            || lower.contains("502") || lower.contains("503") || lower.contains("refused") {
            return "AI 分析要用电脑上的大模型网关（WorkBuddy）。它现在没开或暂时连不上：打开 WorkBuddy，等一会儿再点「重试」。已经分析好的段落会保留，不用从头再来。"
        }
        if lower.contains("429") || lower.contains("限流") || lower.contains("额度") || lower.contains("quota") {
            return "模型额度暂时用完或请求太频繁，过几分钟再点「重试」。"
        }
        if lower.contains("超时") || lower.contains("timeout") {
            return "模型响应太慢超时了，稍后点「重试」；已经分析好的段落会保留。"
        }
        return "可以点「重试」再来一次；还不行的话把上面这行错误发给开发者。"
    }

    // MARK: 结果

    private func content(error: String?) -> some View {
        let doc = review.analysis
        return ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                headline(doc, error: error)
                if !doc.chapters.isEmpty { chapters(doc) }
                if !doc.keyPoints.isEmpty { keyPoints(doc) }
                if !doc.exams.isEmpty { exams(doc) }
                if !doc.difficulties.isEmpty { difficulties(doc) }
                if !doc.confusions.isEmpty { confusions(doc) }
                if !doc.memories.isEmpty { memories(doc) }
                if !doc.terms.isEmpty { terms(doc) }
                if !doc.cards.isEmpty { cards(doc) }
                if !doc.quizzes.isEmpty { quizzes(doc) }
                if !doc.tasks.isEmpty { tasks(doc) }
                footer(doc)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 20)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func headline(_ doc: AnalysisDoc, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(doc.title.isEmpty ? title : doc.title)
                    .font(.system(size: 19, weight: .semibold))
                    .textSelection(.enabled)
                Spacer()
                if review.stale {
                    Text("有新内容").font(.system(size: 11)).foregroundStyle(Color(nsColor: .systemOrange))
                        .help("分析之后又多了句子或标记，重新分析会把它们算进去")
                }
                Button(review.stale ? "重新分析" : "再分析一次") { review.startAnalysis() }
                    .controlSize(.small)
            }
            if !doc.overview.isEmpty {
                Text(doc.overview)
                    .font(.system(size: 13.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
            HStack(spacing: 6) {
                if doc.teacherExamCues > 0 {
                    chip("老师提到考试 \(doc.teacherExamCues) 处", MarkKind.exam.color)
                }
                if doc.teacherEmphasisCues > 0 {
                    chip("老师强调 \(doc.teacherEmphasisCues) 处", MarkKind.important.color)
                }
                ForEach(Array(doc.repeated.prefix(5).enumerated()), id: \.offset) { _, item in
                    chip("\(item.term) ×\(item.count)", .secondary)
                        .help("这节课反复出现的词：多半是核心概念")
                }
            }
            if let error {
                Text("这次重新分析失败了（\(error)），下面是上一次的结果。")
                    .font(.system(size: 11)).foregroundStyle(Color(nsColor: .systemOrange))
            }
        }
    }

    private func chip(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(color.opacity(0.12)))
    }

    // MARK: 各节

    private func section<Content: View>(_ name: String, _ icon: String, _ color: Color, count: Int,
                                        hint: String = "", @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
                Text(name).font(.system(size: 15, weight: .semibold))
                Text("\(count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                if !hint.isEmpty {
                    Text(hint).font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
            content()
        }
    }

    private func refs(_ seqs: [Int]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(seqs.prefix(4)), id: \.self) { seq in
                TimeButton(ms: review.startMs(of: seq), enabled: review.hasAudio,
                           label: review.hasTiming ? nil : "#\(seq)") {
                    review.jump(to: seq)
                }
                .help(review.text(of: seq))
            }
            if seqs.count > 4 {
                Text("+\(seqs.count - 4)").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
    }

    private func card<Content: View>(_ tint: Color = .primary, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) { content() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
            .textSelection(.enabled)
    }

    private func chapters(_ doc: AnalysisDoc) -> some View {
        section("章节速览", "list.bullet.indent", Theme.teal, count: doc.chapters.count) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.chapters) { chapter in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        TimeButton(ms: chapter.startMs, enabled: review.hasAudio) { review.jump(to: chapter.startSeq) }
                            .frame(width: 70, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chapter.title).font(.system(size: 13, weight: .semibold))
                            Text(chapter.summary).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private static func levelInfo(_ level: String) -> (String, Color) {
        switch level {
        case "core": return ("核心", Theme.teal)
        case "extra": return ("了解", .secondary)
        default: return ("重要", Color(nsColor: .systemBlue))
        }
    }

    private func keyPoints(_ doc: AnalysisDoc) -> some View {
        section("重点", "star.fill", MarkKind.important.color, count: doc.keyPoints.count) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.keyPoints) { point in
                    let level = Self.levelInfo(point.level)
                    card {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            chip(level.0, level.1)
                            Text(point.point).font(.system(size: 13.5, weight: .semibold))
                            Spacer(minLength: 6)
                            refs(point.refs)
                        }
                        Text(point.detail).font(.system(size: 12.5)).foregroundStyle(.primary.opacity(0.85))
                    }
                }
            }
        }
    }

    private static func evidenceColor(_ evidence: String) -> Color {
        switch evidence {
        case "teacher_exam", "student_exam": return MarkKind.exam.color
        case "teacher_emphasis", "student_important": return MarkKind.important.color
        default: return .secondary
        }
    }

    private func exams(_ doc: AnalysisDoc) -> some View {
        section("考点", "flag.fill", MarkKind.exam.color, count: doc.exams.count,
                hint: "按证据强弱排序") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.exams) { exam in
                    card(Self.evidenceColor(exam.evidence)) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            chip(exam.evidenceLabel, Self.evidenceColor(exam.evidence))
                                .help(exam.evidence == "ai_guess"
                                      ? "老师没明说、你也没标，是 AI 按内容推测可能考"
                                      : "依据来自引用的原句")
                            Text(exam.point).font(.system(size: 13.5, weight: .semibold))
                            if !exam.form.isEmpty {
                                Text(exam.form).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            refs(exam.refs)
                        }
                        if !exam.answer.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(exam.answer.components(separatedBy: "；").enumerated()), id: \.offset) { _, item in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text("•").foregroundStyle(.tertiary)
                                        Text(item).font(.system(size: 12.5))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func difficulties(_ doc: AnalysisDoc) -> some View {
        section("难点", "bolt.fill", Color(nsColor: .systemPink), count: doc.difficulties.count) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.difficulties) { item in
                    card(Color(nsColor: .systemPink)) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.point).font(.system(size: 13.5, weight: .semibold))
                            Spacer(minLength: 6)
                            refs(item.refs)
                        }
                        labeled("难在", item.why)
                        labeled("讲解", item.explain, strong: true)
                        labeled("课上例子", item.example)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func labeled(_ label: String, _ text: String, strong: Bool = false) -> some View {
        if !text.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 54, alignment: .leading)
                Text(text).font(.system(size: 12.5)).foregroundStyle(strong ? .primary : .secondary)
                    .lineSpacing(2)
            }
        }
    }

    private func confusions(_ doc: AnalysisDoc) -> some View {
        section("你没听懂的地方", "questionmark.circle.fill", MarkKind.confused.color, count: doc.confusions.count,
                hint: "上课按 ⌘2 标的句子") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.confusions) { item in
                    card(MarkKind.confused.color) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.teacherSaid).font(.system(size: 13, weight: .medium))
                            Spacer(minLength: 6)
                            refs([item.seq])
                        }
                        Text(item.explain)
                            .font(.system(size: 12.5))
                            .foregroundStyle(item.answered ? .primary : .secondary)
                            .lineSpacing(2)
                    }
                }
            }
        }
    }

    private func memories(_ doc: AnalysisDoc) -> some View {
        section("记忆点", "brain.head.profile", Color(nsColor: .systemIndigo), count: doc.memories.count) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.memories) { item in
                    card(Color(nsColor: .systemIndigo)) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.item).font(.system(size: 13, weight: .semibold))
                            Spacer(minLength: 6)
                            refs(item.refs)
                        }
                        Text(item.content).font(.system(size: 12.5))
                        if !item.tip.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "lightbulb").font(.system(size: 10.5))
                                    .foregroundStyle(Color(nsColor: .systemYellow))
                                Text(item.tip).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func terms(_ doc: AnalysisDoc) -> some View {
        section("术语", "character.book.closed", Theme.teal, count: doc.terms.count) {
            VStack(spacing: 0) {
                ForEach(doc.terms) { term in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(term.term).font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 180, alignment: .leading)
                        Text(term.translation).font(.system(size: 12.5))
                            .frame(width: 120, alignment: .leading)
                        Text(term.note).font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .background(term.id % 2 == 0 ? Color.primary.opacity(0.03) : .clear)
                }
            }
            .textSelection(.enabled)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func cards(_ doc: AnalysisDoc) -> some View {
        section("抽认卡", "rectangle.on.rectangle.angled", Theme.teal, count: doc.cards.count,
                hint: "点卡片翻面") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 10)], spacing: 10) {
                ForEach(doc.cards) { item in
                    FlashCard(card: item, flipped: review.flipped.contains(item.id)) {
                        if review.flipped.contains(item.id) { review.flipped.remove(item.id) } else { review.flipped.insert(item.id) }
                    }
                }
            }
        }
    }

    private func quizzes(_ doc: AnalysisDoc) -> some View {
        section("自测题", "checklist", Color(nsColor: .systemGreen), count: doc.quizzes.count) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(doc.quizzes) { quiz in
                    card {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(quiz.id + 1).").font(.system(size: 13, weight: .semibold).monospacedDigit())
                            if !quiz.type.isEmpty { chip(quiz.type, Color(nsColor: .systemGreen)) }
                            Text(quiz.question).font(.system(size: 13))
                            Spacer(minLength: 6)
                        }
                        if review.revealed.contains(quiz.id) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(quiz.answer).font(.system(size: 12.5)).foregroundStyle(.secondary)
                                Spacer(minLength: 6)
                                refs(quiz.refs)
                            }
                            .transition(.opacity)
                        } else {
                            Button("显示答案") {
                                withAnimation(Motion.ifAllowed(Motion.swap)) { _ = review.revealed.insert(quiz.id) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func tasks(_ doc: AnalysisDoc) -> some View {
        section("作业与通知", "calendar.badge.clock", Color(nsColor: .systemBlue), count: doc.tasks.count) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(doc.tasks) { task in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "circle").font(.system(size: 10)).foregroundStyle(.secondary)
                        Text(task.text).font(.system(size: 13)).textSelection(.enabled)
                        if !task.due.isEmpty {
                            chip(task.due, Color(nsColor: .systemBlue))
                        }
                        Spacer(minLength: 6)
                        refs(task.refs)
                    }
                }
            }
        }
    }

    private func footer(_ doc: AnalysisDoc) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Divider().opacity(0.4)
            Text("生成于 \(String(doc.createdAt.prefix(16))) · \(doc.model)")
            if !doc.signals.isEmpty { Text(doc.signals.replacingOccurrences(of: "\n", with: " · ")) }
            Text("考点的依据由规则按原句判断，不由模型自称；引用不到原句的结论已被丢弃。")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
    }
}

/// 抽认卡：点一下翻面（正面问题，背面答案）
struct FlashCard: View {
    let card: AnalysisDoc.Card
    let flipped: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            ZStack {
                face(card.q, label: "问", tint: Theme.teal)
                    .opacity(flipped ? 0 : 1)
                face(card.a, label: "答", tint: Color(nsColor: .systemIndigo))
                    .opacity(flipped ? 1 : 0)
                    .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
            }
            .rotation3DEffect(.degrees(flipped && !Motion.reduced ? 180 : 0), axis: (x: 0, y: 1, z: 0),
                              perspective: 0.5)
            .animation(Motion.ifAllowed(.spring(response: 0.42, dampingFraction: 0.82)), value: flipped)
        }
        .buttonStyle(.plain)
    }

    private func face(_ text: String, label: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 10.5, weight: .bold)).foregroundStyle(tint)
            Text(text).font(.system(size: 12.5)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.18)))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
