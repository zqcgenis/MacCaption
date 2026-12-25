import Foundation

struct Transcript {
    private(set) var text = ""
    private var previous = ""
    mutating func ingest(_ value: String) {
        let next = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty, next != previous else { return }
        if previous.isEmpty {
            text += (text.isEmpty ? "" : "\n\n") + next
        } else if next.hasPrefix(previous) {
            text += next.dropFirst(previous.count)
        } else {
            let old = Array(previous), new = Array(next)
            var overlap = 0
            for n in stride(from: min(old.count, new.count), through: 1, by: -1) {
                if old.suffix(n).elementsEqual(new.prefix(n)) { overlap = n; break }
            }
            if overlap == new.count {
                // A window dropping old lines isn't new speech.
            } else if overlap >= 12 {
                text += String(new.dropFirst(overlap))
            } else {
                let common = zip(old, new).prefix(while: { $0 == $1 }).count
                if common >= 12, common >= min(old.count, new.count) / 2, text.hasSuffix(previous) {
                    // Revise the visible provisional ASR tail, not the whole lesson.
                    text.removeLast(previous.count)
                    text += next
                } else {
                    // No reliable alignment: preserve content rather than silently discard it.
                    text += "\n" + next
                }
            }
        }
        previous = next
    }
    mutating func breakSequence() { previous = "" }
}
