import Foundation
@main struct Checks {
    static func main() throws {
        var t = Transcript()
        t.ingest("This is a sentence")
        t.ingest("This is a sentence")
        t.ingest("")
        precondition(t.text == "This is a sentence")
        t.ingest("This is a sentence about memory.")
        precondition(t.text == "This is a sentence about memory.")
        t.ingest("This is a sentence about storage.")
        precondition(t.text == "This is a sentence about storage.")
        t.ingest("about storage. Another sentence.")
        precondition(t.text == "This is a sentence about storage. Another sentence.")
        t.ingest("Another sentence.")
        precondition(t.text == "This is a sentence about storage. Another sentence.")
        t.ingest("Unrelated new paragraph.")
        precondition(t.text.hasSuffix("\nUnrelated new paragraph."))
        t.breakSequence(); t.ingest("继续记录中文和德语：Grüße")
        precondition(t.text.hasSuffix("\n\n继续记录中文和德语：Grüße"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try t.text.write(to: url, atomically: true, encoding: .utf8)
        let loaded = try String(contentsOf: url, encoding: .utf8)
        precondition(loaded == t.text)
        print("PASS: repeated snapshots, empty input, extensions, corrections, rolling windows, discontinuities, resume and UTF-8 save/read.")
    }
}
