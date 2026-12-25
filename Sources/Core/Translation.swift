import Foundation

/// 预留给以后的本地中文翻译。
///
/// 接入方法：写一个类实现 `ParagraphTranslator`，再赋给 `TranscriptKeeper.translator`。
/// 之后每写完一段原文就会自动请求翻译，译文会显示在界面上，也会写进 TXT。
/// 翻译失败不影响原文。可以接 Apple 的 Translation 框架、llama.cpp 或 MLX 上的本地模型。
protocol ParagraphTranslator: AnyObject {
    var displayName: String { get }
    /// 可以在任意线程回调。一次只会请求一段，上一段回来后才会请求下一段。
    func translate(
        _ request: TranslationRequest, completion: @escaping (Result<String, Error>) -> Void)
}

struct TranslationRequest {
    let text: String
    let source: SpeechLanguage
    let target = "zh-Hans"
    /// 这门课的术语，方便保持译名一致。
    let terms: [String]
    /// 上一段原文，帮助理解代词和省略。
    let previous: String
}
