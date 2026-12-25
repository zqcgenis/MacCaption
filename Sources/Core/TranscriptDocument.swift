import Foundation

struct TranscriptSegment: Equatable {
    var text: String
    var start: Date
    var end: Date
    var language: SpeechLanguage
}

struct Paragraph: Codable, Equatable, Identifiable {
    let id: Int
    let time: Date
    let language: SpeechLanguage
    var text: String
    var translation: String?
}

/// 一节课的文稿。
struct TranscriptDocument: Codable, Equatable {
    let course: String
    let startedAt: Date
    private(set) var paragraphs: [Paragraph] = []
    private var lastEnd: Date?

    init(course: String, startedAt: Date) {
        self.course = course
        self.startedAt = startedAt
    }

    var isEmpty: Bool { paragraphs.isEmpty }
    var characterCount: Int { paragraphs.reduce(0) { $0 + $1.text.count } }

    /// 加入一小段新文字。返回这次“写完了”的自然段下标（可以拿去翻译）。
    @discardableResult
    mutating func append(_ segment: TranscriptSegment) -> Int? {
        // 开头的省略号和小写字母都说明上一句其实没说完：去掉误加的标点，接着写。
        let raw = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
            + (raw.last.map { ".…".contains($0) } == true ? "." : "")
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        defer { lastEnd = segment.end }
        let continues = raw.first.map { $0.isLowercase || ".…".contains($0) } == true
        if continues, let last = paragraphs.indices.last {
            while let end = paragraphs[last].text.last, ".…".contains(end) {
                paragraphs[last].text.removeLast()
            }
        }
        if let last = paragraphs.indices.last, !startsParagraph(segment, continues: continues) {
            paragraphs[last].text += " " + text
            return nil
        }
        let finished = paragraphs.indices.last
        paragraphs.append(
            Paragraph(
                id: paragraphs.count, time: segment.start, language: segment.language, text: text))
        return finished
    }

    /// 单独成段的说明文字，例如恢复记录时补上的最后一句。
    mutating func appendNote(_ text: String, at date: Date, language: SpeechLanguage) {
        paragraphs.append(
            Paragraph(id: paragraphs.count, time: date, language: language, text: text))
        lastEnd = .distantPast  // 后面的内容另起一段
    }

    private func startsParagraph(_ segment: TranscriptSegment, continues: Bool) -> Bool {
        guard let last = paragraphs.last else { return true }
        if last.language != segment.language { return true }
        if let lastEnd, segment.start.timeIntervalSince(lastEnd) >= 4 { return true }
        return last.text.count >= 900 || (last.text.count >= 450 && !continues)
    }

    mutating func setTranslation(_ text: String, for index: Int) {
        guard paragraphs.indices.contains(index) else { return }
        paragraphs[index].translation = text
    }

    /// 保存成 TXT 的内容。
    func render() -> String {
        let day = Self.formatter("yyyy-MM-dd HH:mm"), clock = Self.formatter("HH:mm:ss")
        var lines = [
            "课程：\(course)",
            "时间：\(day.string(from: startedAt))",
            "说明：由 MacCaption 2.0 在本机自动识别，没有保存录音。可能有听错的词，术语请对照课件。方括号里是说话的时间。",
            "",
        ]
        for paragraph in paragraphs {
            lines.append("[\(clock.string(from: paragraph.time))] \(paragraph.text)")
            if let translation = paragraph.translation, !translation.isEmpty {
                lines.append("译文：\(translation)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}
