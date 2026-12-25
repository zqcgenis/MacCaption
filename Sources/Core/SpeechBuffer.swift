import Foundation

/// 还没定稿的声音：从上一次定稿的位置开始，一直到最新收到的声音。
///
/// 这里只回答一个问题：可以在哪里切开。切点一律选在停顿处，每一段声音只定稿一次，
/// 所以不会把单词切断，也不会重复。下标单位是“窗口”，一个窗口是 512 个采样（32 毫秒）。
struct SpeechBuffer {
    static let rate = 16_000
    static let window = 512
    static let windowSeconds = Double(window) / Double(rate)

    struct Cut: Equatable {
        enum Kind { case pause, longPause, forced }
        /// 切在这个窗口之前。
        var end: Int
        /// 停顿开始的窗口，用来识别“是不是同一个停顿”。
        var pauseStart: Int
        /// pause：可以试着识别一次；longPause：停得够久，直接定稿；forced：太长了，必须切。
        let kind: Kind
        /// 没有找到停顿，只能切在说话中间。
        var insideSpeech = false
    }

    /// 单次识别的最长时间。whisper 一次最多看 30 秒，留一点余量。
    static let maximumSeconds = 26.0
    private static let preRoll = 12  // 说话开始前保留约 0.4 秒，避免吃掉第一个音
    private static let tail = 8  // 说话结束后保留约 0.25 秒，避免吃掉最后一个音

    private(set) var samples: [Float] = []
    private(set) var origin = 0  // samples[0] 在整次记录里的位置（采样数）
    private var probability: [Float] = []
    private var speaking: [Bool] = []

    var windowCount: Int { speaking.count }
    var seconds: Double { Double(speaking.count) * Self.windowSeconds }
    var hasSpeech: Bool { withoutClicks().contains(true) }
    /// 第一个有人声的窗口，用来计算这段话是几点开始说的。
    var firstSpeech: Int { withoutClicks().firstIndex(of: true) ?? 0 }

    mutating func append(_ newSamples: [Float], probabilities: [Float]) {
        precondition(newSamples.count == probabilities.count * Self.window)
        samples.append(contentsOf: newSamples)
        for value in probabilities {
            // 滞回：超过 0.5 算开始说话，低于 0.35 才算停下，避免在边缘来回跳。
            let wasSpeaking = speaking.last ?? false
            speaking.append(value >= 0.5 || (wasSpeaking && value >= 0.35))
            probability.append(value)
        }
    }

    /// 没有人说话时，只留最近一小段；其余静音直接丢掉，不送去识别。
    mutating func trimLeadingSilence() {
        let speechStart = withoutClicks().firstIndex(of: true) ?? speaking.count
        remove(max(0, speechStart - Self.preRoll))
    }

    /// 定稿：去掉已经识别完的部分。
    mutating func commit(upTo end: Int) { remove(min(end, speaking.count)) }

    func audio(upTo end: Int) -> [Float] {
        Array(samples.prefix(min(end, speaking.count) * Self.window))
    }

    func speechSeconds(from start: Int = 0, upTo end: Int) -> Double {
        guard start < end else { return 0 }
        return Double(speaking.prefix(end).dropFirst(start).filter { $0 }.count) * Self.windowSeconds
    }

    /// 上次出临时结果之后有没有新的人声；只多了静音就不必再识别一遍。
    func hasNewSpeech(since window: Int) -> Bool {
        withoutClicks().dropFirst(window).filter { $0 }.count >= 6
    }

    /// 找一个可以切开的停顿。`tried` 是已经识别过的最后一个停顿，不会重复返回，除非它变成了长停顿。
    func nextCut(tried: Int?) -> Cut? {
        let active = withoutClicks()
        guard let first = active.firstIndex(of: true) else { return nil }
        let limit = Self.windows(Self.maximumSeconds)
        var candidate: Cut?
        var bestPause: (start: Int, length: Int)?

        var index = first
        while index < min(active.count, limit) {
            guard !active[index] else {
                index += 1
                continue
            }
            var end = index
            while end < active.count, !active[end] { end += 1 }
            let pause = Double(end - index) * Self.windowSeconds
            let position = Double(index) * Self.windowSeconds
            let cutAt = index + min(Self.tail, max(1, (end - index) / 2))

            if pause >= 3.0 {
                return Cut(end: index + Self.tail, pauseStart: index, kind: .longPause)
            }
            // 越短的片段越需要明显的停顿，越长的片段越容易接受小停顿。
            let accepted =
                (position >= 1.5 && pause >= 0.45) || (position >= 8 && pause >= 0.30)
                || (position >= 15 && pause >= 0.16)
            if accepted, tried == nil || index > tried! {
                candidate = Cut(end: cutAt, pauseStart: index, kind: .pause)
            }
            if position >= 6, end - index >= 2, end - index >= (bestPause?.length ?? 0) {
                bestPause = (index, end - index)
            }
            index = end
        }

        if active.count < limit { return candidate }
        if let candidate { return candidate }
        if let bestPause {
            let cutAt = bestPause.start + min(Self.tail, max(1, bestPause.length / 2))
            return Cut(end: cutAt, pauseStart: bestPause.start, kind: .forced)
        }
        // 二十多秒一口气没停：切在最像停顿的那一刻。
        let range = Self.windows(16)..<limit
        let quietest = range.min { probability[$0] < probability[$1] } ?? limit - 1
        return Cut(end: quietest + 1, pauseStart: quietest, kind: .forced, insideSpeech: true)
    }

    /// 暂停或结束时，把剩下的全部定稿。
    func finalCut() -> Cut? {
        hasSpeech ? Cut(end: speaking.count, pauseStart: speaking.count, kind: .longPause) : nil
    }

    /// 不到 0.1 秒的“人声”多半是敲击声，不让它打断停顿。最末尾的除外，那可能刚开口。
    private func withoutClicks() -> [Bool] {
        var result = speaking
        var index = 0
        while index < result.count {
            guard result[index] else {
                index += 1
                continue
            }
            var end = index
            while end < result.count, result[end] { end += 1 }
            if end - index < 3, end < result.count {
                for position in index..<end { result[position] = false }
            }
            index = end
        }
        return result
    }

    private mutating func remove(_ windows: Int) {
        guard windows > 0 else { return }
        samples.removeFirst(windows * Self.window)
        speaking.removeFirst(windows)
        probability.removeFirst(windows)
        origin += windows * Self.window
    }

    static func windows(_ seconds: Double) -> Int { Int(seconds / windowSeconds) }
}
