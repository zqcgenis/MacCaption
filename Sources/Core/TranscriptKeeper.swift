import Foundation

/// 保存在本机、用来恢复的进度。正常结束后会删掉。
struct SavedSession: Codable, Equatable {
    var document: TranscriptDocument
    var filePath: String
    /// 退出那一刻还没定稿的临时文字。
    var pending: String
    var savedAt: Date
}

/// 保管文稿：每次定稿都写进 TXT，同时存一份进度，意外退出后可以接着记。
///
/// 所有状态都在内部队列上读写；写文件很快，但也不会卡住界面和识别。
final class TranscriptKeeper {
    var translator: ParagraphTranslator?
    /// 文稿有变化时回调（在内部队列上）。
    var onChange: ((TranscriptDocument) -> Void)?
    /// nil 表示保存成功。保存失败时文字仍在内存里，下次有新内容会自动重试。
    var onSave: ((Error?) -> Void)?

    private let queue = DispatchQueue(label: "maccaption.save", qos: .utility)
    private let sessionURL: URL
    private var document: TranscriptDocument?
    private var file: URL?
    private var pending = ""
    private var pendingWriteScheduled = false
    private var active = false
    private var translationBacklog: [Int] = []
    private var translating = false
    private var terms: [String] = []

    init(sessionURL: URL) { self.sessionURL = sessionURL }

    // MARK: 一节课的开始和结束

    func begin(course: String, at date: Date, file: URL, terms: [String]) {
        queue.sync {
            document = TranscriptDocument(course: course, startedAt: date)
            self.file = file
            self.terms = terms
            pending = ""
            translationBacklog = []
            active = true
        }
    }

    /// 接着上次意外中断的地方继续。
    func resume(_ session: SavedSession, terms: [String]) {
        queue.sync {
            var restored = session.document
            if !session.pending.isEmpty {
                restored.appendNote(
                    "［意外退出前的最后一句，未核对］" + session.pending, at: session.savedAt,
                    language: restored.paragraphs.last?.language ?? .english)
            }
            document = restored
            file = URL(fileURLWithPath: session.filePath)
            self.terms = terms
            pending = ""
            active = true
            writeAll()
            onChange?(restored)
        }
    }

    /// 正常结束：写好最后一次，删掉恢复用的进度。
    func finish() {
        queue.sync {
            if let document, let last = document.paragraphs.indices.last {
                requestTranslation(last)
            }
            pending = ""
            active = false
            if document?.isEmpty == false { writeTranscript() }
            try? FileManager.default.removeItem(at: sessionURL)
            if !translating { document = nil }
        }
    }

    func append(_ segment: TranscriptSegment) {
        queue.async {
            guard self.active, self.document != nil else { return }
            let finished = self.document!.append(segment)
            self.pending = ""
            self.writeAll()
            self.onChange?(self.document!)
            if let finished { self.requestTranslation(finished) }
        }
    }

    /// 临时文字最多每 2 秒存一次，够恢复用，也不会频繁写盘。
    func notePending(_ text: String) {
        queue.async {
            guard self.active, text != self.pending else { return }
            self.pending = text
            guard !self.pendingWriteScheduled else { return }
            self.pendingWriteScheduled = true
            self.queue.asyncAfter(deadline: .now() + 2) {
                self.pendingWriteScheduled = false
                self.writeSession()
            }
        }
    }

    func waitUntilSaved() { queue.sync {} }

    // MARK: 恢复

    static func interruptedSession(at url: URL) -> SavedSession? {
        guard let data = try? Data(contentsOf: url),
            let session = try? JSONDecoder().decode(SavedSession.self, from: data),
            !session.document.isEmpty || !session.pending.isEmpty
        else { return nil }
        return session
    }

    /// 新文件名：课程名_日期_时间.txt；重名时在后面加序号，绝不覆盖已有文件。
    static func newFile(in folder: URL, course: String, at date: Date) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = TranscriptDocument.formatter("yyyy-MM-dd_HH-mm").string(from: date)
        let base = "\(safeName(course))_\(stamp)"
        var candidate = folder.appendingPathComponent(base + ".txt")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base)-\(number).txt")
            number += 1
        }
        return candidate
    }

    static func safeName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return cleaned.isEmpty ? "课堂" : String(cleaned.prefix(60))
    }

    // MARK: 写文件

    private func writeAll() {
        writeTranscript()
        writeSession()
    }

    private func writeTranscript() {
        guard let document, let file else { return }
        do {
            // atomic：先写临时文件再替换，写到一半断电也不会损坏原来的内容。
            try Data(document.render().utf8).write(to: file, options: .atomic)
            onSave?(nil)
        } catch {
            onSave?(error)
        }
    }

    private func writeSession() {
        guard active, let document, let file else { return }
        let session = SavedSession(
            document: document, filePath: file.path, pending: pending, savedAt: Date())
        guard let data = try? JSONEncoder().encode(session) else { return }
        try? FileManager.default.createDirectory(
            at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: sessionURL, options: .atomic)
    }

    // MARK: 翻译（接口已接好，默认没有翻译器）

    private func requestTranslation(_ index: Int) {
        guard translator != nil else { return }
        translationBacklog.append(index)
        translateNext()
    }

    private func translateNext() {
        guard !translating, let translator, let document, !translationBacklog.isEmpty else { return }
        let index = translationBacklog.removeFirst()
        guard document.paragraphs.indices.contains(index) else { return translateNext() }
        let paragraph = document.paragraphs[index]
        let started = document.startedAt
        translating = true
        translator.translate(
            TranslationRequest(
                text: paragraph.text, source: paragraph.language, terms: terms,
                previous: index > 0 ? document.paragraphs[index - 1].text : "")
        ) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                self.translating = false
                // 期间可能已经换了一节课，那就不写回去。
                if case .success(let text) = result, self.document?.startedAt == started {
                    self.document?.setTranslation(text, for: index)
                    self.writeTranscript()
                    if let document = self.document { self.onChange?(document) }
                }
                self.translateNext()
            }
        }
    }
}
