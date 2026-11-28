import Foundation

/// 把 SpeechTranscriber 的"滚动草稿"切成一句一句。
///
/// 为什么需要它：SpeechTranscriber 只在**停顿**时出 final。老师连续讲 20 秒，
/// 中间一个 final 都没有——之前 aula 只在 final 时翻译，于是 20 秒没有译文。
/// AirTranslate 的体感是"一句说完就出译文"，靠的就是在草稿里按句号切。
///
/// 规则：
///  - 草稿里以 . ? ! … 结尾的句子算"说完了"，但要等它后面再冒出 2 个词
///    才定稿（草稿的最后一句标点经常被改，留一点稳定余量）。
///  - 一直不停顿、没标点的长句，超过 `maxWords` 个词就在逗号处（没有就硬切）先定一段。
///  - final 到了：剩下的全部定稿，然后清零，等下一段。
///  - 按**词数**记已定稿进度，而不是按字符——草稿改标点/大小写时不会错位。
struct SentenceStreamer {

    /// 当前这段（两个 final 之间）已定稿的词数
    private(set) var committedWords = 0
    var settleWords = 2
    var maxWords = 32

    /// 喂一条草稿。返回新定稿的句子和剩下没说完的尾巴。
    mutating func update(volatile text: String) -> (sentences: [String], tail: String) {
        let words = Self.words(text)
        guard words.count > committedWords else { return ([], "") }
        let rest = Array(words[committedWords...])
        var pieces = Self.split(rest)   // 每个元素是一句的词
        var tail: [String] = []
        if let last = pieces.last, !Self.endsSentence(last.last ?? "") {
            tail = pieces.removeLast()
        }
        // 稳定余量：尾巴不够长，最后一句先不定
        if tail.count < settleWords, !pieces.isEmpty {
            let held = pieces.removeLast()
            tail = held + tail
        }
        // 长句保护：一直没标点
        if pieces.isEmpty, tail.count > maxWords {
            let cut = Self.cutPoint(tail, limit: maxWords - 4)
            pieces = [Array(tail[..<cut])]
            tail = Array(tail[cut...])
        }
        var out: [String] = []
        for piece in pieces {
            committedWords += piece.count
            if let sentence = Self.clean(piece) { out.append(sentence) }
        }
        return (out, tail.joined(separator: " "))
    }

    /// final 到了：把这段没定稿的部分全部定稿，并开始新的一段。
    mutating func finish(final text: String) -> [String] {
        let words = Self.words(text)
        let rest = words.count > committedWords ? Array(words[committedWords...]) : []
        committedWords = 0
        return Self.split(rest).compactMap(Self.clean)
    }

    mutating func reset() { committedWords = 0 }

    // MARK: - 工具

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    static func endsSentence(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ".?!…".contains(last)
    }

    /// 按句末标点切；最后一组可能没有标点（就是尾巴）
    static func split(_ words: [String]) -> [[String]] {
        var pieces: [[String]] = []
        var current: [String] = []
        for word in words {
            current.append(word)
            if endsSentence(word) {
                pieces.append(current)
                current = []
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// 长句切点：优先在 limit 之前最后一个逗号后面切
    static func cutPoint(_ words: [String], limit: Int) -> Int {
        let bound = min(limit, words.count)
        for index in stride(from: bound - 1, through: 4, by: -1) where words[index].hasSuffix(",") {
            return index + 1
        }
        return bound
    }

    /// 去掉开头残留的标点（新一段常以 ". Ante" 开头），全是标点的丢掉
    static func clean(_ words: [String]) -> String? {
        var text = words.joined(separator: " ")
        while let first = text.first, ".,;:?!… ".contains(first) {
            text.removeFirst()
        }
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return text
    }
}
