import Foundation

enum PipelineEvent {
    /// 定稿的文字，不会再变。
    case segment(TranscriptSegment)
    /// 临时识别结果，随时会变；空字符串表示清掉。
    case preview(String)
    /// 还没被识别过的声音有多长（秒），也就是延迟。
    case lag(Double)
    case problem(String)
}

protocol Recognizing: AnyObject {
    func recognize(
        _ samples: [Float], language: SpeechLanguage, prompt: String,
        quality: WhisperEngine.Quality
    ) throws -> Recognition
    func tokenCount(_ text: String) -> Int
}

extension WhisperEngine: Recognizing {}

/// 声音进，文字出。
///
/// 收到的声音先进 `SpeechBuffer`；遇到停顿就把还没定稿的部分整体识别一次，记成一个“检查点”。
/// 到下一个停顿时，带着后面的话再识别一次：如果上一个检查点的位置仍然是句号，说明那句话真的
/// 说完了，才定稿；否则继续留着。切点全在停顿处，每段声音只定稿一次，所以不断词、不重复。
///
/// 同一时间只有一次识别在进行，缓冲区长度有上限，所以运行多久延迟都不会累积。
/// 所有状态都只在 `audioQueue` 上读写。
final class LecturePipeline {
    struct Settings {
        var language: SpeechLanguage = .english
        var glossary = Glossary()
        var showsPreview = true
    }

    /// 在内部队列上回调。
    var onEvent: ((PipelineEvent) -> Void)?

    /// 已经识别过、但还不确定句子是否说完的停顿。
    private struct Checkpoint {
        var cut: SpeechBuffer.Cut
        let text: String
        /// 文字是从更长的识别结果里分出来的，不是单独识别的。
        var derived = false
    }

    private let audioQueue = DispatchQueue(label: "maccaption.audio", qos: .userInitiated)
    private let speechQueue = DispatchQueue(label: "maccaption.recognize", qos: .userInitiated)
    private let engine: Recognizing
    private let detector: VoiceDetecting

    private var settings: Settings
    private var pendingSettings: Settings?
    private var closedOldLanguage = false
    private var normalizer = LevelNormalizer()
    private var buffer = SpeechBuffer()
    private var carry: [Float] = []
    private var received = 0
    private var anchors: [(sample: Int, date: Date)] = []

    private var busy = false
    private var checkpoints: [Checkpoint] = []
    private var context = ""
    private var contextEnd = Date.distantPast
    private var cutInsideSpeech = false
    private var coveredWindows = 0
    private var previewedWindows = 0
    private var previewCost = 0.0
    private var flushCompletions: [() -> Void] = []

    init(engine: Recognizing, detector: VoiceDetecting, settings: Settings) {
        self.engine = engine
        self.detector = detector
        self.settings = settings
    }

    // MARK: 对外接口（任意线程可调用）

    /// `date` 是这批声音结束的时刻。
    func feed(_ samples: [Float], at date: Date = Date()) {
        audioQueue.async { self.receive(samples, at: date) }
    }

    /// 切换语言时，已经说出来的部分先按原来的语言识别完。
    func update(_ new: Settings) {
        audioQueue.async {
            if new.language != self.settings.language, self.busy || self.buffer.hasSpeech {
                self.pendingSettings = new
            } else {
                self.settings = new
                self.pendingSettings = nil
                self.closedOldLanguage = false
            }
            self.advance()
        }
    }

    /// 把剩下的声音全部识别完再回调。暂停、结束和退出时使用。
    func flush(_ completion: @escaping () -> Void) {
        audioQueue.async {
            if !self.carry.isEmpty {
                let missing = SpeechBuffer.window - self.carry.count
                let last = self.anchors.last?.date ?? Date()
                self.receive(Array(repeating: 0, count: missing), at: last)
            }
            self.flushCompletions.append(completion)
            self.advance()
        }
    }

    /// 重新开始听之前调用：清掉静音检测的记忆，前后两次录入互不影响。
    func resetDetector() {
        audioQueue.async {
            self.detector.reset()
            self.normalizer = LevelNormalizer()
        }
    }

    /// 等待内部队列空闲（测试用）。
    func waitUntilIdle() {
        while true {
            var working = false
            audioQueue.sync { working = busy }
            if !working { return }
            speechQueue.sync {}
        }
    }

    // MARK: 收声音

    private func receive(_ samples: [Float], at date: Date) {
        carry.append(contentsOf: samples)
        let usable = carry.count / SpeechBuffer.window * SpeechBuffer.window
        guard usable > 0 else { return }
        let block = Array(carry.prefix(usable))
        carry.removeFirst(usable)
        let probabilities = detector.probabilities(normalizer.apply(block))
        buffer.append(block, probabilities: probabilities)
        received += usable
        anchors.append((received, date))
        advance()
    }

    /// 决定下一步：切、留着继续听，还是先出一版临时结果。
    private func advance() {
        while !busy {
            let before = buffer.windowCount
            buffer.trimLeadingSilence()
            shiftMarks(by: before - buffer.windowCount)
            dropOldAnchors()

            let limit = SpeechBuffer.maximumSeconds
            if let new = pendingSettings, buffer.seconds < limit {
                // 切换前说的话按原来的语言收尾一次；之后新来的声音就用新的语言，不必等老师停下来。
                if !closedOldLanguage, let cut = buffer.finalCut() {
                    closedOldLanguage = true
                    decode(cut)
                    return
                }
                settings = new
                pendingSettings = nil
                closedOldLanguage = false
                context = ""
                continue
            }
            if !flushCompletions.isEmpty, buffer.seconds < limit {
                if let cut = buffer.finalCut() {
                    decode(cut)
                    return
                }
                let completions = flushCompletions
                flushCompletions = []
                completions.forEach { $0() }
                return
            }
            guard let cut = buffer.nextCut(tried: checkpoints.last?.cut.pauseStart) else {
                previewIfDue()
                return
            }
            if let last = checkpoints.last {
                let speech = buffer.speechSeconds(upTo: last.cut.end)
                let doubtful = last.derived && TextRules.isSparse(last.text, speechSeconds: speech)
                // 停顿变长了：刚才在这里识别过，直接定稿，不用再识别一遍。
                if cut.kind == .longPause, last.cut.pauseStart == cut.pauseStart, !doubtful {
                    settle(last.text, end: last.cut.end, pauseStart: last.cut.pauseStart)
                    continue
                }
                // 太长了必须切：切在最近的检查点。句子没说完就不留句号。
                if cut.kind == .forced {
                    let complete = TextRules.isComplete(last.text, language: settings.language)
                    settle(
                        complete ? last.text : TextRules.withoutFalseEnding(last.text),
                        end: last.cut.end, pauseStart: last.cut.pauseStart)
                    continue
                }
            }
            decode(cut)
        }
    }

    // MARK: 识别

    /// 上一次识别到哪里、结果是什么，用来检查这一次有没有漏掉新增的那一截。
    private struct Reference {
        let text: String
        let end: Int  // 采样
        let newSpeech: Double
    }

    private func decode(_ cut: SpeechBuffer.Cut) {
        busy = true
        let reference = checkpoints.last.map {
            Reference(
                text: $0.text, end: $0.cut.end * SpeechBuffer.window,
                newSpeech: buffer.speechSeconds(from: $0.cut.end, upTo: cut.end))
        }
        let audio = buffer.audio(upTo: cut.end)
        let speech = buffer.speechSeconds(upTo: cut.end)
        let language = settings.language, glossary = settings.glossary
        let previous = currentContext()
        // 万一电脑太忙、积压超过 40 秒，就换用更快的方式追上来，但不丢声音。
        let quality: WhisperEngine.Quality = buffer.seconds > 40 ? .fast : .final
        speechQueue.async {
            let outcome = Result {
                try self.recognizeCompletely(
                    audio, speechSeconds: speech, reference: reference, language: language,
                    glossary: glossary, previous: previous, quality: quality)
            }
            self.audioQueue.async {
                self.busy = false
                self.coveredWindows = max(self.coveredWindows, cut.end)
                self.finish(outcome, cut: cut, language: language)
                self.reportLag()
                self.advance()
            }
        }
    }

    private func finish(
        _ outcome: Result<Recognition, Error>, cut: SpeechBuffer.Cut, language: SpeechLanguage
    ) {
        switch outcome {
        case .success(let result) where cut.kind == .pause:
            previewedWindows = max(previewedWindows, cut.end)
            for checkpoint in checkpoints.reversed() {
                guard
                    let split = TextRules.confirmedSplit(
                        earlier: checkpoint.text, later: result.text)
                else { continue }
                // 带后文的识别断句更准，但偶尔会漏词；漏了就用当时单独识别的结果。
                let complete =
                    TextRules.words(split.head).count >= TextRules.words(checkpoint.text).count - 1
                settle(
                    complete ? split.head : checkpoint.text, end: checkpoint.cut.end,
                    pauseStart: checkpoint.cut.pauseStart)
                var rest = cut
                rest.end -= checkpoint.cut.end
                rest.pauseStart -= checkpoint.cut.end
                checkpoints = [Checkpoint(cut: rest, text: split.tail, derived: true)]
                emit(.preview(split.tail))
                return
            }
            checkpoints.append(Checkpoint(cut: cut, text: result.text))
            emit(.preview(result.text))
        case .success(let result):
            settle(
                cut.insideSpeech ? TextRules.withoutFalseEnding(result.text) : result.text,
                end: cut.end, pauseStart: cut.pauseStart, insideSpeech: cut.insideSpeech)
        case .failure(let error):
            let seconds = Int((Double(cut.end) * SpeechBuffer.windowSeconds).rounded(.up))
            emit(.problem("有约 \(seconds) 秒没有识别成功：\(error.localizedDescription)"))
            settle(
                "［这里约 \(seconds) 秒识别失败］", end: cut.end, pauseStart: cut.pauseStart)
        }
    }

    /// 定稿，并把这部分声音从内存里删掉。
    private func settle(
        _ recognized: String, end: Int, pauseStart: Int, insideSpeech: Bool = false
    ) {
        let start = date(atWindow: buffer.firstSpeech), finish = date(atWindow: pauseStart)
        let text =
            cutInsideSpeech
            ? TextRules.removeOverlap(previous: context, next: recognized) : recognized
        // 切在说话中间时多留 0.4 秒，避免丢掉半个单词；重复的词在下一段开头去掉。
        let removed = insideSpeech ? max(1, end - 12) : end
        buffer.commit(upTo: removed)
        shiftMarks(by: removed)
        checkpoints = []
        cutInsideSpeech = insideSpeech
        emit(.preview(""))
        guard !text.isEmpty else { return }
        context = PromptBuilder.tail(of: context.isEmpty ? text : context + " " + text)
        contextEnd = finish
        emit(
            .segment(
                TranscriptSegment(
                    text: text, start: start, end: finish, language: settings.language)))
    }

    /// 识别整段，并检查新增的部分有没有漏掉：多了人声、文字却没变长，就把那一截单独再识别一次。
    private func recognizeCompletely(
        _ audio: [Float], speechSeconds: Double, reference: Reference?, language: SpeechLanguage,
        glossary: Glossary, previous: String, quality: WhisperEngine.Quality
    ) throws -> Recognition {
        var result = try recognizeCarefully(
            audio, speechSeconds: speechSeconds, language: language, glossary: glossary,
            previous: previous, quality: quality)
        guard let reference, reference.newSpeech >= 0.4, reference.end < audio.count else {
            return result
        }
        let known = TextRules.words(reference.text)
        let pieces = result.text.split(separator: " ").map(String.init)
        guard
            let matched = TextRules.alignedPrefix(
                known, in: pieces.map { TextRules.words($0).joined() }),
            Double(pieces.count - matched) < reference.newSpeech * 0.8
        else { return result }

        let rest = try recognizeCarefully(
            Array(audio[reference.end...]), speechSeconds: reference.newSpeech, language: language,
            glossary: glossary,
            previous: PromptBuilder.tail(of: previous + " " + reference.text), quality: quality)
        guard TextRules.words(rest.text).count > pieces.count - matched else { return result }
        let head =
            known.count > matched + 1 ? reference.text : pieces[..<matched].joined(separator: " ")
        result.text = head + " " + rest.text
        return result
    }

    /// 识别一次，结果可疑就去掉提示词再试一次，取更可信的那个。只在 `speechQueue` 上调用。
    private func recognizeCarefully(
        _ audio: [Float], speechSeconds: Double, language: SpeechLanguage, glossary: Glossary,
        previous: String, quality: WhisperEngine.Quality
    ) throws -> Recognition {
        let prompt = PromptBuilder.prompt(
            terms: glossary.terms, previous: previous, language: language,
            count: engine.tokenCount)
        var result = try engine.recognize(
            audio, language: language, prompt: prompt, quality: quality)

        func wordCount(_ text: String) -> Int { TextRules.words(text).count }
        let looped = TextRules.hasLoop(result.text)
        let echoed = TextRules.isPromptEcho(result.text, terms: glossary.terms)
        let sparse = TextRules.isSparse(result.text, speechSeconds: speechSeconds)
        // 声音很短却冒出一长串字，多半是照着提示词编的。
        let invented = TextRules.isTooFast(result.text, speechSeconds: speechSeconds)
        if looped || echoed || sparse || invented {
            let retry = try engine.recognize(
                audio, language: language, prompt: "", quality: quality)
            let better = !TextRules.hasLoop(retry.text)
                && (looped || echoed || invented || wordCount(retry.text) > wordCount(result.text))
            if better { result = retry }
        }
        result.text = TextRules.collapseLoops(result.text)
        if TextRules.isHallucination(result, speechSeconds: speechSeconds) { result.text = "" }
        result.text = glossary.corrected(result.text)
        return result
    }

    // MARK: 临时结果

    private func previewIfDue() {
        guard settings.showsPreview, buffer.seconds < SpeechBuffer.maximumSeconds,
            buffer.hasNewSpeech(since: previewedWindows)
        else { return }
        // 电脑越慢，临时结果出得越少，保证不影响正式识别。
        let grown = Double(buffer.windowCount - previewedWindows) * SpeechBuffer.windowSeconds
        guard grown >= max(1.0, previewCost * 3) else { return }

        busy = true
        let end = buffer.windowCount
        let audio = buffer.audio(upTo: end)
        let speech = buffer.speechSeconds(upTo: end)
        let language = settings.language, glossary = settings.glossary
        let previous = currentContext()
        speechQueue.async {
            let began = Date()
            let prompt = PromptBuilder.prompt(
                terms: glossary.terms, previous: previous, language: language,
                count: self.engine.tokenCount)
            let result = try? self.engine.recognize(
                audio, language: language, prompt: prompt, quality: .preview)
            let cost = Date().timeIntervalSince(began)
            self.audioQueue.async {
                self.busy = false
                self.previewCost = cost
                self.previewedWindows = max(self.previewedWindows, end)
                self.coveredWindows = max(self.coveredWindows, end)
                if let result, !TextRules.hasLoop(result.text),
                    !TextRules.isPromptEcho(result.text, terms: glossary.terms),
                    !TextRules.isHallucination(result, speechSeconds: speech)
                {
                    self.emit(.preview(glossary.corrected(result.text)))
                }
                self.reportLag()
                self.advance()
            }
        }
    }

    // MARK: 辅助

    /// 隔了半分钟以上就不再参考前文，多半已经换了话题。
    private func currentContext() -> String {
        let start = date(atWindow: buffer.firstSpeech)
        return start.timeIntervalSince(contextEnd) > 30 ? "" : context
    }

    private func date(atWindow window: Int) -> Date {
        let sample = buffer.origin + window * SpeechBuffer.window
        guard let anchor = anchors.first(where: { $0.sample >= sample }) ?? anchors.last else {
            return Date()
        }
        return anchor.date.addingTimeInterval(
            -Double(anchor.sample - sample) / Double(SpeechBuffer.rate))
    }

    private func dropOldAnchors() {
        guard anchors.count > 2_000, let keep = anchors.firstIndex(where: { $0.sample >= buffer.origin })
        else { return }
        anchors.removeFirst(keep)
    }

    private func shiftMarks(by windows: Int) {
        guard windows > 0 else { return }
        coveredWindows = max(0, coveredWindows - windows)
        previewedWindows = max(0, previewedWindows - windows)
        // 检查点记的是缓冲区里的位置，缓冲区前面删掉多少，位置就要往前移多少。
        for index in checkpoints.indices {
            checkpoints[index].cut.end -= windows
            checkpoints[index].cut.pauseStart -= windows
        }
    }

    private func reportLag() {
        let waiting = max(0, buffer.windowCount - coveredWindows)
        emit(.lag(Double(waiting) * SpeechBuffer.windowSeconds))
    }

    private func emit(_ event: PipelineEvent) { onEvent?(event) }
}
