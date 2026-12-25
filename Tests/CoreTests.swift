import Foundation

// 不需要模型的测试：断句、分段、文稿、自动保存和恢复。用 Tests/run.sh 运行。

var failures = 0
func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if condition { print("  通过  \(name)") } else {
        failures += 1
        print("  失败  \(name)  \(detail())")
    }
}

// MARK: 用数字代替声音，精确检查有没有漏、有没有重复

/// 每个窗口里写着自己的编号；sample[0] 非零表示有人声。
func encode(window index: Int, speech: Bool) -> [Float] {
    var samples = [Float](repeating: 0, count: SpeechBuffer.window)
    samples[0] = speech ? 0.5 : 0
    samples[1] = Float(index + 1) / Float(1 << 22)
    return samples
}

final class FakeDetector: VoiceDetecting {
    func reset() {}
    func probabilities(_ samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count, by: SpeechBuffer.window).map { samples[$0] != 0 ? 0.95 : 0.02 }
    }
}

/// 每 10 个窗口算一个“单词”。句子结尾加句号、下一句大写；同时模仿 whisper 的坏习惯：
/// 不管话说没说完，都在声音末尾加一个句号。
final class FakeRecognizer: Recognizing {
    let sentenceEnds: Set<Int>
    let cost: (WhisperEngine.Quality, Int) -> Double
    let speed: Double
    private(set) var finals = 0, longest = 0
    init(ends: Set<Int>, speed: Double, cost: @escaping (WhisperEngine.Quality, Int) -> Double) {
        sentenceEnds = ends
        self.cost = cost
        self.speed = speed
    }
    func tokenCount(_ text: String) -> Int { text.count / 4 }
    func recognize(
        _ samples: [Float], language: SpeechLanguage, prompt: String, quality: WhisperEngine.Quality
    ) throws -> Recognition {
        if quality != .preview {
            finals += 1
            longest = max(longest, samples.count)
        }
        usleep(UInt32(cost(quality, samples.count) / speed * 1_000_000))
        var words: [Int] = []
        for start in stride(from: 0, to: samples.count, by: SpeechBuffer.window)
        where samples[start] != 0 {
            let word = (Int(samples[start + 1] * Float(1 << 22)) - 1) / 10
            if words.last != word { words.append(word) }
        }
        var result = Recognition()
        result.text = words.enumerated().map { position, word in
            let starts = position == 0 || sentenceEnds.contains(words[position - 1])
            let ends = sentenceEnds.contains(word) || position == words.count - 1
            return (starts ? "W" : "w") + "\(word)" + (ends ? "." : "")
        }.joined(separator: " ")
        result.confidence = 0.9
        return result
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 模拟一节课：句子长短不一，句中有犹豫，偶尔一口气讲很久，偶尔长时间安静。
func lecture(hours: Double, seed: UInt64) -> (speech: [Bool], ends: Set<Int>) {
    var random = SplitMix(state: seed)
    var speech: [Bool] = []
    var ends = Set<Int>()
    let total = Int(hours * 3_600 / SpeechBuffer.windowSeconds)
    func alignedAppend(_ value: Bool, _ words: Int) {
        speech.append(contentsOf: repeatElement(value, count: words * 10))
    }
    while speech.count < total {
        let monologue = Int.random(in: 0..<40, using: &random) == 0
        let parts = monologue ? 1 : Int.random(in: 1...4, using: &random)
        for part in 0..<parts {
            alignedAppend(true, monologue ? 150 : Int.random(in: 2...22, using: &random))
            if part == parts - 1 { ends.insert(speech.count / 10 - 1) }
            let pause = part == parts - 1 ? Int.random(in: 1...6, using: &random) : Int.random(in: 1...3, using: &random)
            alignedAppend(false, pause)
        }
        if Int.random(in: 0..<60, using: &random) == 0 { alignedAppend(false, 400) }
    }
    return (speech, ends)
}

/// 按 `speed` 倍速实时喂给流程，返回定稿的单词编号和最大延迟。
func simulate(
    hours: Double, seed: UInt64, speed: Double,
    cost: @escaping (WhisperEngine.Quality, Int) -> Double
) -> (missing: Int, repeated: Int, outOfOrder: Int, total: Int, maxLag: Double, early: Double, late: Double, longest: Double, sentences: Int, broken: Int, segments: [TranscriptSegment]) {
    let (speech, ends) = lecture(hours: hours, seed: seed)
    let recognizer = FakeRecognizer(ends: ends, speed: speed, cost: cost)
    let pipeline = LecturePipeline(engine: recognizer, detector: FakeDetector(), settings: .init())
    var segments: [TranscriptSegment] = [], lags: [Double] = []
    pipeline.onEvent = { event in
        switch event {
        case .segment(let segment): segments.append(segment)
        case .lag(let seconds): lags.append(seconds)
        default: break
        }
    }
    let origin = Date(timeIntervalSince1970: 1_800_000_000)
    let began = DispatchTime.now().uptimeNanoseconds
    var index = 0
    while index < speech.count {
        let end = min(speech.count, index + 3)
        var chunk: [Float] = []
        for window in index..<end { chunk += encode(window: window, speech: speech[window]) }
        let time = Double(end) * SpeechBuffer.windowSeconds
        pipeline.feed(chunk, at: origin.addingTimeInterval(time))
        let target = began + UInt64(time / speed * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        if target > now { usleep(UInt32((target - now) / 1_000)) }
        index = end
    }
    let done = DispatchSemaphore(value: 0)
    pipeline.flush { done.signal() }
    done.wait()

    var expected: [Int] = []
    for (window, value) in speech.enumerated() where value && expected.last != window / 10 { expected.append(window / 10) }
    let heard = segments.flatMap { TextRules.words($0.text) }.compactMap { Int($0.dropFirst()) }
    let counts = Dictionary(heard.map { ($0, 1) }, uniquingKeysWith: +)
    let missing = expected.filter { counts[$0] == nil }.count
    let repeated = counts.values.filter { $0 > 1 }.count
    let outOfOrder = zip(heard, heard.dropFirst()).filter { $0 >= $1 }.count
    // 句号出现在并没有说完的地方，就是断句错误。
    let broken = segments.flatMap { $0.text.split(separator: " ") }.filter { piece in
        guard piece.hasSuffix("."), let word = Int(piece.dropFirst().dropLast()) else { return false }
        return !ends.contains(word)
    }.count
    // 比较开头和结尾各四分之一的平均延迟：如果会累积，结尾一定明显更大。
    func average(_ values: ArraySlice<Double>) -> Double { values.reduce(0, +) / Double(max(1, values.count)) }
    let quarter = lags.count / 4
    return (missing, repeated, outOfOrder, expected.count, lags.max() ?? 0,
            average(lags.prefix(quarter)), average(lags.suffix(quarter)), Double(recognizer.longest) / Double(SpeechBuffer.rate), ends.count, broken, segments)
}

print("一、连续 3 小时（加速模拟）")
do {
    // M5 Pro 上每次识别预计不到 1 秒，这里按更慢的情况算。
    let run = simulate(hours: 3, seed: 7, speed: 150) { quality, _ in quality == .preview ? 0.4 : 0.9 }
    check(run.missing == 0, "没有漏字", "漏了 \(run.missing) / \(run.total)")
    check(run.repeated == 0, "没有重复", "重复 \(run.repeated)")
    check(run.outOfOrder == 0, "顺序正确", "\(run.outOfOrder)")
    check(run.late < run.early + 1.5, "延迟没有累积", String(format: "开头平均 %.1f 秒，结尾平均 %.1f 秒", run.early, run.late))
    check(run.longest <= 30, "单次识别不超过 30 秒", "\(run.longest)")
    check(Double(run.broken) < Double(run.sentences) * 0.02, "句子基本不被切断", "\(run.broken) / \(run.sentences)")
    print(String(format: "        %d 个词，%d 句，断错 %d 处；平均延迟：开头 %.1f 秒，结尾 %.1f 秒",
                 run.total, run.sentences, run.broken, run.early, run.late))
    let last = run.segments.last!.end.timeIntervalSince(Date(timeIntervalSince1970: 1_800_000_000))
    check(abs(last - 3 * 3_600) < 60, "3 小时后时间标记仍然准确", "\(last)")
}
print("二、电脑很忙、识别变慢时")
do {
    let run = simulate(hours: 0.5, seed: 11, speed: 60) { quality, count in
        quality == .preview ? 2.0 : 2.5 + Double(count) / 16_000 * 0.2
    }
    check(run.missing == 0 && run.repeated == 0 && run.outOfOrder == 0, "仍然不漏字、不重复", "漏 \(run.missing)，重复 \(run.repeated)")
    check(run.late < run.early + 4, "延迟没有累积", String(format: "开头平均 %.1f 秒，结尾平均 %.1f 秒", run.early, run.late))
    print(String(format: "        平均延迟：开头 %.1f 秒，结尾 %.1f 秒，最大 %.1f 秒", run.early, run.late, run.maxLag))
}

print("二之二、老师一直说话时切换语言")
do {
    /// 单词后面带上识别时用的语言，方便检查切换的时刻。
    final class Tagged: Recognizing {
        func tokenCount(_ text: String) -> Int { text.count / 4 }
        func recognize(_ samples: [Float], language: SpeechLanguage, prompt: String, quality: WhisperEngine.Quality) throws -> Recognition {
            usleep(3_000)
            var words: [Int] = []
            for start in stride(from: 0, to: samples.count, by: SpeechBuffer.window) where samples[start] != 0 {
                let word = (Int(samples[start + 1] * Float(1 << 22)) - 1) / 10
                if words.last != word { words.append(word) }
            }
            return Recognition(text: words.map { "\(language.rawValue)\($0)" }.joined(separator: " "), noSpeech: 0, confidence: 0.9)
        }
    }
    let pipeline = LecturePipeline(engine: Tagged(), detector: FakeDetector(), settings: .init())
    var heard: [(SpeechLanguage, String)] = []
    pipeline.onEvent = { if case .segment(let segment) = $0 { heard.append((segment.language, segment.text)) } }
    for index in 0..<600 {
        if index == 300 { pipeline.update(.init(language: .german)) }
        pipeline.feed(encode(window: index, speech: true))
        usleep(300)
    }
    let done = DispatchSemaphore(value: 0)
    pipeline.flush { done.signal() }
    done.wait()
    let words = heard.flatMap { TextRules.words($0.1) }
    let english = words.filter { $0.hasPrefix("en") }.compactMap { Int($0.dropFirst(2)) }
    let german = words.filter { $0.hasPrefix("de") }.compactMap { Int($0.dropFirst(2)) }
    check(Set(english + german) == Set(0..<60), "切换时不漏字", "\(english.count) + \(german.count)")
    check((english.max() ?? 0) <= 33 && (german.min() ?? 99) <= 34, "一两秒内换到新语言", "en 到 \(english.max() ?? -1)，de 从 \(german.min() ?? -1)")
    check(heard.allSatisfy { language, text in TextRules.words(text).allSatisfy { $0.hasPrefix(language.rawValue) } }, "段落标注的语言正确")
}

print("三、断句和防幻觉")
do {
    check(TextRules.isComplete("This is a Toffoli gate.", language: .english), "完整句子")
    check(!TextRules.isComplete("So the next one is the.", language: .english), "以 the 结尾不算完")
    check(!TextRules.isComplete("And then we...", language: .english), "省略号不算完")
    check(!TextRules.isComplete("Dann haben wir die.", language: .german), "德语冠词结尾不算完")
    check(TextRules.isComplete("Das ist ein endlicher Automat.", language: .german), "德语完整句子")
    func result(_ text: String, noSpeech: Float = 0.1, confidence: Float = 0.9) -> Recognition {
        Recognition(text: text, noSpeech: noSpeech, confidence: confidence)
    }
    check(TextRules.isHallucination(result("Thanks for watching!"), speechSeconds: 3), "删掉片尾语")
    check(TextRules.isHallucination(result("Untertitel der Amara.org-Community"), speechSeconds: 3), "删掉字幕组署名")
    check(TextRules.isHallucination(result("Thank you.", confidence: 0.3), speechSeconds: 1), "删掉可疑的 Thank you")
    check(!TextRules.isHallucination(result("Thank you."), speechSeconds: 1.2), "保留真的 Thank you")
    check(TextRules.isHallucination(result("[BLANK_AUDIO]"), speechSeconds: 3), "删掉空白标记")
    let loop = "we have to go " + String(repeating: "to the store ", count: 9) + "now"
    check(TextRules.collapseLoops(loop) == "we have to go to the store now", "折叠原地打转", TextRules.collapseLoops(loop))
    let fine = "No, no, no, this is very, very important."
    check(TextRules.collapseLoops(fine) == fine, "正常的重复不动")
    check(TextRules.isPromptEcho("Toffoli gate, Fredkin gate, qubit, ancilla", terms: ["Toffoli gate", "Fredkin gate", "qubit", "ancilla"]), "认出照念术语表")
    check(!TextRules.isPromptEcho("The Toffoli gate acts on a qubit.", terms: ["Toffoli gate", "Fredkin gate", "qubit"]), "正常提到术语不误判")
    let whole = "I am willing to put my life on the line. So if I release it."
    check(TextRules.confirmedSplit(earlier: "I am willing to put my life.", later: whole) == nil, "句中停顿不算说完")
    let split = TextRules.confirmedSplit(earlier: "I'm willing to put my life on the line.", later: whole)
    check(split?.head == "I am willing to put my life on the line." && split?.tail == "So if I release it.", "真的说完才定稿", "\(String(describing: split))")
    check(TextRules.confirmedSplit(earlier: "We use e.g.", later: "We use e.g. a gate here.") == nil, "缩写不算句子结尾")
    check(TextRules.isTooFast("I don't want to see this, but I don't want to see this.", speechSeconds: 0.6), "拦下快得不可能的句子")
    check(TextRules.removeOverlap(previous: "we apply the gate", next: "the gate twice.") == "twice.", "去掉接缝处的重复")
}

print("四、术语表")
do {
    let glossary = Glossary(text: "# 注释\nToffoli gate\n\nto folly => Toffoli\nqubit\n")
    check(glossary.terms == ["Toffoli gate", "Toffoli", "qubit"], "读取术语", "\(glossary.terms)")
    check(glossary.corrected("The To Folly gate.") == "The Toffoli gate.", "固定改错", glossary.corrected("The To Folly gate."))
    check(glossary.corrected("into follying") == "into follying", "不误改别的词")
    let long = (0..<200).map { "term\($0)" }
    let prompt = PromptBuilder.prompt(terms: long, previous: "", language: .english) { $0.count / 3 }
    check(prompt.count / 3 <= 150, "提示词不超长", "\(prompt.count / 3)")
}

print("五、文稿")
let base = Date(timeIntervalSince1970: 1_800_000_000)
func segment(_ text: String, _ start: Double, _ end: Double, _ language: SpeechLanguage = .english) -> TranscriptSegment {
    TranscriptSegment(text: text, start: base.addingTimeInterval(start), end: base.addingTimeInterval(end), language: language)
}
do {
    var document = TranscriptDocument(course: "测试", startedAt: base)
    document.append(segment("So the next gate is the.", 0, 3))
    document.append(segment("one we saw last week.", 4, 6))
    check(document.paragraphs.count == 1 && document.paragraphs[0].text == "So the next gate is the one we saw last week.", "接回被打断的句子", document.paragraphs.map(\.text).joined(separator: "|"))
    document.append(segment("If I let it swing...", 7, 8))
    document.append(segment("...from one meter.", 9, 10))
    check(document.paragraphs[0].text.hasSuffix("If I let it swing from one meter."), "接回省略号断开的句子", document.paragraphs[0].text)
    document.append(segment("New topic.", 20, 22))
    check(document.paragraphs.count == 2, "停顿较久时另起一段")
    document.append(segment("Guten Tag.", 23, 24, .german))
    check(document.paragraphs.count == 3, "切换语言时另起一段")
}

print("六、自动保存和意外退出恢复")
do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("maccaption-test-\(UUID().uuidString)")
    let sessionURL = folder.appendingPathComponent("support/session.json")
    let file = try TranscriptKeeper.newFile(in: folder, course: "a/b: 量子", at: base)
    check(file.lastPathComponent.hasPrefix("a b  量子_"), "课程名里的非法字符会替换", file.lastPathComponent)
    var keeper: TranscriptKeeper? = TranscriptKeeper(sessionURL: sessionURL)
    keeper!.begin(course: "量子", at: base, file: file, terms: [])
    keeper!.append(segment("First sentence.", 0, 2))
    keeper!.append(segment("Second sentence.", 3, 5))
    keeper!.notePending("and this one")
    keeper!.notePending("and this one was not finis")
    Thread.sleep(forTimeInterval: 2.2)
    keeper!.waitUntilSaved()
    let saved = try String(contentsOf: file, encoding: .utf8)
    check(saved.contains("First sentence. Second sentence."), "每次定稿都已写进 TXT")
    let another = try TranscriptKeeper.newFile(in: folder, course: "a/b: 量子", at: base)
    check(another != file, "重名时不覆盖")
    keeper = nil  // 模拟程序突然消失：没有调用 finish

    let found = TranscriptKeeper.interruptedSession(at: sessionURL)
    check(found?.document.paragraphs.count == 1 && found?.pending == "and this one was not finis", "能找到没结束的记录")
    let second = TranscriptKeeper(sessionURL: sessionURL)
    second.resume(found!, terms: [])
    second.append(segment("After the restart.", 60, 62))
    second.waitUntilSaved()
    let restored = try String(contentsOf: file, encoding: .utf8)
    check(restored.contains("Second sentence.") && restored.contains("not finis") && restored.contains("After the restart."), "恢复后接着写同一个文件")
    second.notePending("late preview")
    second.finish()
    Thread.sleep(forTimeInterval: 2.2)
    second.waitUntilSaved()
    check(TranscriptKeeper.interruptedSession(at: sessionURL) == nil, "正常结束后不再提示恢复")
    check(FileManager.default.fileExists(atPath: file.path), "TXT 保留")
    let sounds = FileManager.default.enumerator(atPath: folder.path)!.compactMap { $0 as? String }.filter { !$0.hasSuffix(".txt") && !$0.hasSuffix(".json") && $0.contains(".") }
    check(sounds.isEmpty, "没有留下任何录音文件", "\(sounds)")

    // 保存失败时不丢字，下次自动重试
    let blocked = folder.appendingPathComponent("later/lecture.txt")
    let third = TranscriptKeeper(sessionURL: sessionURL)
    var errors = 0
    third.onSave = { if $0 != nil { errors += 1 } }
    third.begin(course: "x", at: base, file: blocked, terms: [])
    third.append(segment("Kept in memory.", 0, 1))
    third.waitUntilSaved()
    try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
    third.append(segment("Now it works.", 2, 3))
    third.waitUntilSaved()
    let text = try String(contentsOf: blocked, encoding: .utf8)
    check(errors == 1 && text.contains("Kept in memory. Now it works."), "保存失败后自动补上", "\(errors)")
    third.finish()

    // 翻译接口
    final class Mock: ParagraphTranslator {
        let displayName = "mock"
        func translate(_ request: TranslationRequest, completion: @escaping (Result<String, Error>) -> Void) {
            DispatchQueue.global().async { completion(.success("【\(request.text.prefix(5))】")) }
        }
    }
    let mock = Mock()
    let fourth = TranscriptKeeper(sessionURL: sessionURL)
    fourth.translator = mock
    let bilingual = folder.appendingPathComponent("bilingual.txt")
    fourth.begin(course: "x", at: base, file: bilingual, terms: [])
    fourth.append(segment("Alpha one.", 0, 1))
    fourth.append(segment("Beta two.", 10, 11))
    Thread.sleep(forTimeInterval: 0.2)
    fourth.waitUntilSaved()
    check(try String(contentsOf: bilingual, encoding: .utf8).contains("译文：【Alpha】"), "翻译接口可用，译文写进 TXT")
    fourth.finish()
    try? FileManager.default.removeItem(at: folder)
} catch { check(false, "自动保存", "\(error)") }

print("七、采样率转换")
do {
    func tone(_ frequency: Double, rate: Int, seconds: Double) -> [Float] {
        (0..<Int(Double(rate) * seconds)).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / Double(rate))) }
    }
    func loudness(_ samples: ArraySlice<Float>) -> Double {
        (samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, samples.count))).squareRoot()
    }
    for rate in [48_000, 44_100, 24_000, 96_000, 16_000] {
        var resampler = StreamResampler(inputRate: rate)
        let output = resampler.process(tone(1_000, rate: rate, seconds: 2))
        let middle = output.dropFirst(2_000).dropLast(2_000)
        check(abs(output.count - 32_000) < 40 && abs(loudness(middle) - 0.3536) < 0.004, "\(rate) Hz 转换后音量不变", "\(output.count) \(loudness(middle))")
        var second = StreamResampler(inputRate: rate)
        let input = tone(700, rate: rate, seconds: 1)
        var pieces: [Float] = [], offset = 0
        for size in [1, 7, 480, 1_024, 333] { pieces += second.process(Array(input[offset..<offset + size])); offset += size }
        pieces += second.process(Array(input[offset...]))
        var whole = StreamResampler(inputRate: rate)
        check(pieces == whole.process(input), "\(rate) Hz 分块与整块结果一致")
    }
    var filter = StreamResampler(inputRate: 48_000)
    let hiss = filter.process(tone(11_000, rate: 48_000, seconds: 1))
    check(loudness(hiss.dropFirst(500).dropLast(500)) < 0.0005, "高频不会混叠成杂音", "\(loudness(hiss[...]))")
}

print(failures == 0 ? "\n全部通过" : "\n有 \(failures) 项失败")
exit(failures == 0 ? 0 : 1)
