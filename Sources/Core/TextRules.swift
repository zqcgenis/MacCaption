import Foundation

/// 对识别结果的检查：句子是否说完、是不是幻觉、有没有原地打转。
enum TextRules {
    // MARK: 句子是否完整

    /// 以这些词结尾时，即使识别结果带了句号，也多半只是话说到一半的停顿。
    private static let dangling: [SpeechLanguage: Set<String>] = [
        .english: [
            "a", "an", "the", "and", "or", "but", "because", "if", "of", "to", "for", "from",
            "with", "as", "at", "by", "into", "than", "which", "whose", "is", "are", "was", "were",
            "be", "my", "your", "our", "their", "its", "very", "we", "i", "they", "um", "uh",
            "when", "while", "whether", "between", "about", "let's",
        ],
        .german: [
            "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer",
            "eines", "und", "oder", "aber", "weil", "dass", "wenn", "ob", "als", "mit", "von",
            "zum", "zur", "für", "im", "am", "vom", "beim", "sehr", "mein", "unser", "ihre",
            "ich", "wir", "äh", "ähm", "also", "bzw",
        ],
    ]

    static func isComplete(_ text: String, language: SpeechLanguage) -> Bool {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = body.last, "\"'”’»)]".contains(last) { body.removeLast() }
        guard let last = body.last, ".?!。？！".contains(last) else { return false }
        if body.hasSuffix("..") || body.hasSuffix("…") { return false }
        guard let word = words(body).last else { return false }
        return !(dangling[language]?.contains(word) ?? false)
    }

    /// 对照前后两次识别，判断前一次的结尾是不是真的句子结尾。
    ///
    /// `earlier` 是识别到某个停顿为止的文字，`later` 是带着后面的话重新识别的文字。whisper 总爱在
    /// 声音末尾加句号，所以单看 `earlier` 不可靠；带上后文再识别，如果那个位置仍然是句号，才算说完。
    /// 返回 `later` 里属于前半部分和后半部分的文字；句子还没结束或对不上时返回 nil。
    static func confirmedSplit(earlier: String, later: String) -> (head: String, tail: String)? {
        let old = words(earlier)
        let pieces = later.split(separator: " ").map(String.init)
        guard let match = alignedPrefix(old, in: pieces.map { words($0).joined() }) else { return nil }
        guard match > 0, match < pieces.count else { return nil }
        var ending = pieces[match - 1]
        while let last = ending.last, "\"'”’»)]".contains(last) { ending.removeLast() }
        guard let mark = ending.last, ".?!".contains(mark), !ending.hasSuffix("..") else { return nil }
        // 真正的句子结尾，后面应该以大写字母开头；“e.g.”、“z. B.”之类的缩写不是。
        guard let next = pieces[match].first(where: { $0.isLetter || $0.isNumber }),
            !next.isLowercase
        else { return nil }
        return (
            pieces[..<match].joined(separator: " "), pieces[match...].joined(separator: " ")
        )
    }

    /// `old` 对应 `new` 的前几个词。两次识别会有个别词不同，所以按编辑距离找最合适的位置。
    static func alignedPrefix(_ old: [String], in new: [String]) -> Int? {
        guard !old.isEmpty, !new.isEmpty else { return nil }
        var row = Array(0...new.count)
        for (index, word) in old.enumerated() {
            var next = [index + 1]
            next.reserveCapacity(new.count + 1)
            for column in 1...new.count {
                let change = row[column - 1] + (word == new[column - 1] ? 0 : 1)
                next.append(min(change, row[column] + 1, next[column - 1] + 1))
            }
            row = next
        }
        let best = row.min() ?? 0
        guard Double(best) <= max(1, Double(old.count) * 0.34) else { return nil }
        let candidates = row.indices.filter { row[$0] == best && $0 > 0 }
        // 距离相同时，优先选最后一个词能对上的，其次选长度最接近的。
        return candidates.first { new[$0 - 1] == old.last }
            ?? candidates.min { abs($0 - old.count) < abs($1 - old.count) }
    }

    // MARK: 幻觉

    /// 声音里的人声很短，文字却很多：正常人说不了这么快，多半是照着上文编的。
    static func isTooFast(_ text: String, speechSeconds: Double) -> Bool {
        let count = words(text).count
        return count >= 3 && Double(count) > max(0.35, speechSeconds) * 7
    }

    /// 说了好几秒却只有寥寥几个词：多半漏掉了一截。
    static func isSparse(_ text: String, speechSeconds: Double) -> Bool {
        speechSeconds > 2.5 && Double(words(text).count) < speechSeconds
    }

    /// 训练数据里的字幕组署名和片尾语，课堂上不可能出现，见到就删。
    private static let alwaysWrong = [
        "amara.org", "untertitel im auftrag", "untertitelung des zdf", "untertitel der",
        "copyright wdr", "swr 20", "subtitles by", "thanks for watching",
        "thank you for watching", "please subscribe", "like and subscribe",
        "vielen dank fürs zuschauen",
    ]
    /// 静音或杂音里常冒出来的短句。只有在声音本身很可疑时才删，因为老师也可能真的这么说。
    private static let suspicious: Set<String> = [
        "thank you", "thanks", "you", "bye", "bye bye", "okay", "so", "yeah", "oh", "hmm", "mm",
        "vielen dank", "danke", "tschüss", "ja", "so so", "das wars",
    ]

    static func isHallucination(_ result: Recognition, speechSeconds: Double) -> Bool {
        let plain = words(result.text).joined(separator: " ")
        if plain.isEmpty || isTooFast(result.text, speechSeconds: speechSeconds) { return true }
        let lowered = result.text.lowercased()
        if alwaysWrong.contains(where: lowered.contains), plain.count < 90 { return true }
        // 整段只有一个括号标记，例如 (applause) 或 [BLANK_AUDIO]。
        let trimmed = lowered.trimmingCharacters(in: .whitespaces)
        if let first = trimmed.first, let last = trimmed.last, "([（".contains(first),
            ")]）".contains(last)
        {
            return true
        }
        guard suspicious.contains(plain) else { return false }
        return speechSeconds < 0.5 || result.noSpeech > 0.5 || result.confidence < 0.55
    }

    /// 识别结果其实是把术语表念了一遍。
    static func isPromptEcho(_ text: String, terms: [String]) -> Bool {
        guard terms.count >= 3 else { return false }
        let plain = " " + words(text).joined(separator: " ") + " "
        guard plain.count > 12 else { return false }
        let list = terms.map { words($0).joined(separator: " ") }
        for start in 0...(list.count - 3)
        where plain.contains(" " + list[start..<start + 3].joined(separator: " ") + " ") {
            return true
        }
        return false
    }

    // MARK: 原地打转（同一句话重复很多遍）

    static func hasLoop(_ text: String) -> Bool { collapseLoops(text) != text }

    static func collapseLoops(_ text: String) -> String {
        let pieces = text.split(separator: " ").map(String.init)
        let plain = pieces.map { words($0).joined() }
        var kept: [String] = []
        var index = 0
        while index < pieces.count {
            var skipped = false
            for length in 1...12 where index + length * 3 <= pieces.count {
                let pattern = plain[index..<index + length]
                var repeats = 1
                while index + (repeats + 1) * length <= pieces.count,
                    plain[(index + repeats * length)..<(index + (repeats + 1) * length)]
                        .elementsEqual(pattern)
                {
                    repeats += 1
                }
                // 单个词说三四遍很正常（“no, no, no”），长句子重复三遍就不正常了。
                let allowed = length == 1 ? 5 : (length <= 3 ? 3 : 2)
                if repeats > allowed {
                    kept.append(contentsOf: pieces[index..<index + length])
                    index += repeats * length
                    skipped = true
                    break
                }
            }
            if !skipped {
                kept.append(pieces[index])
                index += 1
            }
        }
        return kept.joined(separator: " ")
    }

    // MARK: 接缝

    /// 明知道话没说完时，去掉 whisper 习惯性加在末尾的句号。
    static func withoutFalseEnding(_ text: String) -> String {
        var body = text
        while let last = body.last, ".…".contains(last) || last.isWhitespace { body.removeLast() }
        return body
    }

    /// 只有在说话中间硬切时才可能重复一两个词，把重复的部分去掉。
    static func removeOverlap(previous: String, next: String) -> String {
        let old = words(previous), pieces = next.split(separator: " ").map(String.init)
        let fresh = pieces.map { words($0).joined() }
        for length in stride(from: min(4, old.count, fresh.count), through: 1, by: -1)
        where old.suffix(length).elementsEqual(fresh.prefix(length)) {
            return pieces.dropFirst(length).joined(separator: " ")
        }
        return next
    }

    /// 小写单词，去掉标点，保留词内的连字符和撇号。
    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).compactMap { piece in
            let word = piece.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            return word.isEmpty ? nil : word
        }
    }
}
