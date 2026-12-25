import Foundation

/// 编译后的自检：用一段自带的英文录音走一遍完整流程，确认模型、Metal 和断句都正常。
/// 用法：MacCaption --selftest 模型 静音检测模型 录音.wav 应该出现的词…
enum SelfTest {
    static func runIfRequested(_ arguments: [String]) -> Int32? {
        guard let start = arguments.firstIndex(of: "--selftest") else { return nil }
        let values = Array(arguments[(start + 1)...])
        guard values.count >= 3 else {
            print("用法：--selftest 模型 静音检测模型 录音.wav 应该出现的词…")
            return 2
        }
        do {
            WhisperEngine.verboseLog = true
            let loading = Date()
            let engine = try WhisperEngine(modelPath: values[0])
            let detector = try SileroDetector(modelPath: values[1])
            WhisperEngine.verboseLog = false
            print(String(format: "载入用时 %.1f 秒", Date().timeIntervalSince(loading)))

            let audio = try WavFile.read(values[2])
            // 第一次识别包含 Metal 预热，单独跑掉，不计入速度。
            _ = try engine.recognize(
                Array(audio.prefix(32_000)), language: .english, prompt: "", quality: .preview)
            let began = Date()
            let text = transcribe(audio, engine: engine, detector: detector)
            let cost = Date().timeIntervalSince(began)
            let length = Double(audio.count) / Double(SpeechBuffer.rate)
            print("识别结果：\(text)")
            print(String(format: "%.1f 秒的录音用了 %.2f 秒，速度是实时的 %.0f 倍", length, cost, length / cost))

            let found = TextRules.words(text)
            let missing = values.dropFirst(3).filter { !found.contains($0.lowercased()) }
            if missing.isEmpty {
                print("自检通过")
                return 0
            }
            print("自检未通过，缺少：\(missing.joined(separator: "、"))")
            return 1
        } catch {
            print("自检未通过：\(error.localizedDescription)")
            return 1
        }
    }

    /// 把整段声音按 0.1 秒一块送进正式流程，返回全部定稿文字。
    static func transcribe(
        _ audio: [Float], engine: Recognizing, detector: VoiceDetecting,
        settings: LecturePipeline.Settings = .init(), onEvent: ((PipelineEvent) -> Void)? = nil
    ) -> String {
        let pipeline = LecturePipeline(engine: engine, detector: detector, settings: settings)
        var pieces: [String] = []
        pipeline.onEvent = { event in
            if case .segment(let segment) = event { pieces.append(segment.text) }
            onEvent?(event)
        }
        let origin = Date()
        var offset = 0
        while offset < audio.count {
            let end = min(audio.count, offset + 1_600)
            let time = origin.addingTimeInterval(Double(end) / Double(SpeechBuffer.rate))
            pipeline.feed(Array(audio[offset..<end]), at: time)
            pipeline.waitUntilIdle()
            offset = end
        }
        let done = DispatchSemaphore(value: 0)
        pipeline.flush { done.signal() }
        done.wait()
        return pieces.joined(separator: " ")
    }
}
