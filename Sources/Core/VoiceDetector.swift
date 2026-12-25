import CWhisper
import Foundation

protocol VoiceDetecting: AnyObject {
    /// `samples.count` 必须是 512 的整数倍；每 512 个采样返回一个人声概率。
    func probabilities(_ samples: [Float]) -> [Float]
    func reset()
}

/// Silero VAD：判断每 32 毫秒里有没有人声。连续调用时会保留状态，所以适合长时间运行。
final class SileroDetector: VoiceDetecting {
    private let context: OpaquePointer

    init(modelPath: String) throws {
        WhisperEngine.installLogFilter()
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw EngineError.missingFile(modelPath)
        }
        var parameters = whisper_vad_default_context_params()
        parameters.n_threads = 1
        parameters.use_gpu = false
        guard let context = whisper_vad_init_from_file_with_params(modelPath, parameters) else {
            throw EngineError.loadFailed(modelPath)
        }
        self.context = context
        whisper_vad_reset_state(context)
    }

    deinit { whisper_vad_free(context) }

    func reset() { whisper_vad_reset_state(context) }

    func probabilities(_ samples: [Float]) -> [Float] {
        let expected = samples.count / SpeechBuffer.window
        guard expected > 0 else { return [] }
        let succeeded = samples.withUnsafeBufferPointer {
            whisper_vad_detect_speech_no_reset(context, $0.baseAddress, Int32($0.count))
        }
        let count = Int(whisper_vad_n_probs(context))
        guard succeeded, count == expected, let values = whisper_vad_probs(context) else {
            // 检测失败时当作有人声：宁可多识别，也不能悄悄漏掉。
            return Array(repeating: 1, count: expected)
        }
        return Array(UnsafeBufferPointer(start: values, count: count))
    }
}

/// 老师离得远时声音很小，先放大到合适的音量再交给静音检测。只影响检测，不影响识别。
struct LevelNormalizer {
    private var peak: Float = 0.05

    mutating func apply(_ samples: [Float]) -> [Float] {
        var loudest: Float = 0
        for value in samples { loudest = max(loudest, abs(value)) }
        let seconds = Float(samples.count) / Float(SpeechBuffer.rate)
        // 变响时立刻跟上，变轻时大约 8 秒减半，避免停顿时把底噪放大成人声。
        peak = max(loudest, peak * pow(0.5, seconds / 8), 0.004)
        let gain = min(60, max(1, 0.35 / peak))
        return gain == 1 ? samples : samples.map { max(-1, min(1, $0 * gain)) }
    }
}
