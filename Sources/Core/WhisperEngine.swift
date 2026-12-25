import CWhisper
import Foundation

enum SpeechLanguage: String, CaseIterable, Codable, Identifiable {
    case english = "en"
    case german = "de"

    var id: String { rawValue }
    var title: String { self == .english ? "英语" : "德语" }
}

enum EngineError: LocalizedError {
    case missingFile(String)
    case loadFailed(String)
    case inference(Int32)

    var errorDescription: String? {
        switch self {
        case .missingFile(let path): return "找不到文件：\(path)"
        case .loadFailed(let path): return "无法载入：\(path)"
        case .inference(let code): return "识别失败（代码 \(code)）"
        }
    }
}

struct Recognition {
    var text = ""
    /// 0…1，越大越可能不是人声。
    var noSpeech: Float = 0
    /// 0…1，每个词的平均概率。
    var confidence: Float = 0
}

/// 包一层 whisper.cpp 的 C 接口。识别必须始终在同一个串行队列里进行。
final class WhisperEngine {
    /// 识别库的日志默认只保留警告和错误；自检时打开，方便排查 Metal 问题。
    static var verboseLog = false

    private let context: OpaquePointer
    private let threads: Int32

    init(modelPath: String, usesGPU: Bool = true) throws {
        WhisperEngine.installLogFilter()
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw EngineError.missingFile(modelPath)
        }
        var parameters = whisper_context_default_params()  // 默认启用 flash attention
        parameters.use_gpu = usesGPU
        guard let context = whisper_init_from_file_with_params(modelPath, parameters) else {
            throw EngineError.loadFailed(modelPath)
        }
        self.context = context
        threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
    }

    deinit { whisper_free(context) }

    static func installLogFilter() {
        whisper_log_set({ level, message, _ in
            guard let message else { return }
            let important = level == GGML_LOG_LEVEL_WARN || level == GGML_LOG_LEVEL_ERROR
            guard important || WhisperEngine.verboseLog else { return }
            let text = String(cString: message)
            // 数 token 个数时识别库会顺带报一条“错误”，其实是正常用法。
            guard !text.hasPrefix("whisper_tokenize") else { return }
            FileHandle.standardError.write(Data(text.utf8))
        }, nil)
    }

    func tokenCount(_ text: String) -> Int { Int(whisper_token_count(context, text)) }

    enum Quality { case final, fast, preview }

    func recognize(
        _ samples: [Float], language: SpeechLanguage, prompt: String, quality: Quality
    ) throws -> Recognition {
        // 太短的声音补一点静音，whisper 不处理 1 秒以下的输入。
        var audio = samples
        let minimum = 17_600
        if audio.count < minimum {
            audio.append(contentsOf: repeatElement(0, count: minimum - audio.count))
        }

        var options = whisper_full_default_params(
            quality == .final ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        options.n_threads = threads
        options.print_progress = false
        options.print_realtime = false
        options.print_timestamps = false
        options.no_context = true  // 上下文由 prompt 明确传入，不让错误在内部越滚越大
        options.suppress_nst = true  // 不输出 [Music]、(applause) 之类的标记
        switch quality {
        case .final:
            options.temperature_inc = 0.4
        case .fast:
            options.greedy.best_of = 1
            options.temperature_inc = 0.4
        case .preview:
            options.greedy.best_of = 1
            options.temperature_inc = 0
            options.no_timestamps = true
            options.single_segment = true
        }

        let status: Int32 = language.rawValue.withCString { languagePointer in
            prompt.withCString { promptPointer in
                options.language = languagePointer
                options.initial_prompt = prompt.isEmpty ? nil : promptPointer
                return audio.withUnsafeBufferPointer { buffer in
                    whisper_full(context, options, buffer.baseAddress, Int32(buffer.count))
                }
            }
        }
        guard status == 0 else { throw EngineError.inference(status) }

        var result = Recognition()
        var probability: Float = 0
        var tokens = 0
        let endOfText = whisper_token_eot(context)
        for segment in 0..<whisper_full_n_segments(context) {
            if let text = whisper_full_get_segment_text(context, segment) {
                result.text += String(cString: text)
            }
            result.noSpeech = max(
                result.noSpeech, whisper_full_get_segment_no_speech_prob(context, segment))
            for token in 0..<whisper_full_n_tokens(context, segment)
            where whisper_full_get_token_id(context, segment, token) < endOfText {
                probability += whisper_full_get_token_p(context, segment, token)
                tokens += 1
            }
        }
        result.text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        result.confidence = tokens > 0 ? probability / Float(tokens) : 0
        return result
    }
}
