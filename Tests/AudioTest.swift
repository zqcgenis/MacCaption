import Foundation

// 用真实录音检查完整流程。用法：Tests/audio.sh 模型.bin 录音.wav [en|de] [术语表.txt]
let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    print("用法：audio-test 模型 静音检测模型 录音.wav [en|de] [术语表.txt]")
    exit(2)
}
/// 设置环境变量 TRACE=1 时，打印每一次识别的原始结果，方便排查漏字。
final class TracingEngine: Recognizing {
    let inner: WhisperEngine
    let trace = ProcessInfo.processInfo.environment["TRACE"] != nil
    init(_ inner: WhisperEngine) { self.inner = inner }
    func tokenCount(_ text: String) -> Int { inner.tokenCount(text) }
    func recognize(
        _ samples: [Float], language: SpeechLanguage, prompt: String, quality: WhisperEngine.Quality
    ) throws -> Recognition {
        let result = try inner.recognize(samples, language: language, prompt: prompt, quality: quality)
        if trace, quality != .preview {
            print(String(format: "    · %.1f 秒%@ → %@", Double(samples.count) / 16_000, prompt.isEmpty ? "（无提示）" : "", result.text))
        }
        return result
    }
}
let usesGPU = ProcessInfo.processInfo.environment["NO_GPU"] == nil
let engine = TracingEngine(try WhisperEngine(modelPath: arguments[1], usesGPU: usesGPU))
let detector = try SileroDetector(modelPath: arguments[2])
let audio = try WavFile.read(arguments[3])
var settings = LecturePipeline.Settings()
settings.language = arguments.count > 4 ? SpeechLanguage(rawValue: arguments[4]) ?? .english : .english
if arguments.count > 5 { settings.glossary = Glossary(text: try String(contentsOfFile: arguments[5], encoding: .utf8)) }
settings.showsPreview = ProcessInfo.processInfo.environment["PREVIEW"] != nil

let clock = TranscriptDocument.formatter("mm:ss.S")
var first: Date?
let began = Date()
var document = TranscriptDocument(course: "测试", startedAt: Date())
_ = SelfTest.transcribe(audio, engine: engine, detector: detector, settings: settings) { event in
    switch event {
    case .segment(let segment):
        if first == nil { first = segment.start }
        document.append(segment)
        print("[\(String(format: "%6.1f", segment.start.timeIntervalSince(began))) → \(String(format: "%6.1f", segment.end.timeIntervalSince(began)))] \(segment.text)")
    case .problem(let text): print("!! \(text)")
    default: break
    }
}
print("--- 合并后")
for paragraph in document.paragraphs { print("¶ \(paragraph.text)\n") }
print(String(format: "用时 %.1f 秒，录音 %.1f 秒", Date().timeIntervalSince(began), Double(audio.count) / 16_000))
