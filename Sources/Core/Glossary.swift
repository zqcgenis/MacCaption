import Foundation

/// 一门课的术语表。文件里一行一个术语；“听错的词 => 正确的词”是固定改错规则；# 开头是注释。
struct Glossary {
    private struct Correction {
        let pattern: NSRegularExpression
        let replacement: String
    }

    private(set) var terms: [String] = []
    private var corrections: [Correction] = []

    init(text: String = "") {
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let sides = line.components(separatedBy: "=>").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if sides.count == 2, !sides[0].isEmpty, !sides[1].isEmpty {
                let escaped = NSRegularExpression.escapedPattern(for: sides[0])
                let whole = "(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
                if let pattern = try? NSRegularExpression(pattern: whole, options: .caseInsensitive) {
                    corrections.append(Correction(pattern: pattern, replacement: sides[1]))
                }
                if !terms.contains(sides[1]) { terms.append(sides[1]) }
            } else if sides.count == 1, !terms.contains(line) {
                terms.append(line)
            }
        }
    }

    func corrected(_ text: String) -> String {
        corrections.reduce(text) { current, correction in
            correction.pattern.stringByReplacingMatches(
                in: current, range: NSRange(current.startIndex..., in: current),
                withTemplate: NSRegularExpression.escapedTemplate(for: correction.replacement))
        }
    }
}

/// 识别前给 whisper 的提示：课程术语，加上刚才那句话的结尾，让前后文接得上。
enum PromptBuilder {
    /// whisper 最多看 224 个提示 token，超出的会从开头截掉，所以要自己控制长度。
    static let termBudget = 130

    static func prompt(
        terms: [String], previous: String, language: SpeechLanguage, count: (String) -> Int
    ) -> String {
        let intro = language == .english ? "Lecture. Key terms: " : "Vorlesung. Fachbegriffe: "
        let opening =
            language == .english
            ? "Good morning, everyone. Let's get started."
            : "Guten Morgen zusammen. Fangen wir an."
        var chosen = terms
        while !chosen.isEmpty, count(intro + chosen.joined(separator: ", ") + ".") > termBudget {
            chosen.removeLast(max(1, chosen.count / 10))
        }
        let list = chosen.isEmpty ? "" : intro + chosen.joined(separator: ", ") + ". "
        return list + (previous.isEmpty ? opening : previous)
    }

    /// 取最后大约 200 个字符，从完整的单词开始。
    static func tail(of text: String, limit: Int = 200) -> String {
        guard text.count > limit else { return text }
        let end = text.suffix(limit)
        guard let space = end.firstIndex(of: " ") else { return String(end) }
        return String(end[end.index(after: space)...])
    }
}
