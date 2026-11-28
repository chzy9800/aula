import Foundation
import NaturalLanguage

/// 能识别、能翻译成中文的口语语言。
/// 实测（macOS 27）：这 9 种 SpeechTranscriber 都支持，到简体中文的系统翻译包都已安装。
struct SpokenLanguage: Identifiable, Hashable {
    /// 识别用的 locale（BCP-47，连字符）
    let id: String
    let name: String
    /// 用来判断"这段文字是哪种语言"
    let nl: NLLanguage
    /// Apple 翻译用的源语言代码
    let translationCode: String

    /// 中文讲课不用翻译成中文
    var isTarget: Bool { translationCode.hasPrefix("zh") }

    /// 中日韩不用空格分词，按句末标点断句
    var isCJK: Bool { ["zh", "ja", "ko"].contains(where: { translationCode.hasPrefix($0) }) }

    static let all: [SpokenLanguage] = [
        SpokenLanguage(id: "es-ES", name: "西班牙语", nl: .spanish, translationCode: "es"),
        SpokenLanguage(id: "en-US", name: "英语", nl: .english, translationCode: "en"),
        SpokenLanguage(id: "it-IT", name: "意大利语", nl: .italian, translationCode: "it"),
        SpokenLanguage(id: "fr-FR", name: "法语", nl: .french, translationCode: "fr"),
        SpokenLanguage(id: "de-DE", name: "德语", nl: .german, translationCode: "de"),
        SpokenLanguage(id: "pt-BR", name: "葡萄牙语", nl: .portuguese, translationCode: "pt"),
        SpokenLanguage(id: "zh-CN", name: "中文", nl: .simplifiedChinese, translationCode: "zh-Hans"),
        SpokenLanguage(id: "ja-JP", name: "日语", nl: .japanese, translationCode: "ja"),
        SpokenLanguage(id: "ko-KR", name: "韩语", nl: .korean, translationCode: "ko"),
    ]

    static func find(_ id: String) -> SpokenLanguage? { all.first { $0.id == id } }

    static let spanish = all[0]

    /// 自动识别最多同时听几种：系统最多预约 5 种语言模型，再多识别服务也吃不消
    static let maxCandidates = 4
}
