import AVFoundation
import AppKit
import Combine
import SwiftUI

/// 每秒变化很多次的数字单独放，避免整篇文稿跟着反复刷新。
final class MeterModel: ObservableObject {
    @Published var level: Float = 0
    @Published var elapsed: TimeInterval = 0
    @Published var lag: Double = 0
}

/// 界面背后的总控。除了标明的地方，都只在主线程上使用。
final class LectureRecorder: ObservableObject {
    enum Phase { case loading, unavailable, ready, recording, paused, finishing }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var paragraphs: [Paragraph] = []
    @Published private(set) var preview = ""
    @Published private(set) var characterCount = 0
    @Published private(set) var status = "正在载入识别模型…"
    @Published private(set) var problem = ""
    @Published private(set) var recoverable: SavedSession?
    @Published private(set) var courses: [String] = []
    @Published private(set) var folder: URL

    @Published var course: String { didSet { defaults.set(course, forKey: "course") } }
    @Published var language: SpeechLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: "language")
            applySettings()
        }
    }
    @Published var input: InputKind {
        didSet {
            defaults.set(input.rawValue, forKey: "input")
            if phase == .recording, input != oldValue { switchInput() }
        }
    }
    @Published var showsPreview: Bool {
        didSet {
            defaults.set(showsPreview, forKey: "showsPreview")
            applySettings()
        }
    }

    let meter = MeterModel()

    private let defaults = UserDefaults.standard
    private let support: URL
    private let keeper: TranscriptKeeper
    private var pipeline: LecturePipeline?
    private var source: AudioSource?
    private var sessionFile: URL?
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var recordedBefore: TimeInterval = 0
    private var startedAt = Date()
    private var reconnecting = false
    private var silentSince = Date()
    private var heardSomething = false
    private var openedAt = Date()

    // 音频线程写、主线程读，用锁保护。
    private let meterLock = NSLock()
    private var latestLevel: Float = 0
    private var latestSamplesAt = Date()

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        support = home.appendingPathComponent("Library/Application Support/MacCaption 2")
        keeper = TranscriptKeeper(sessionURL: support.appendingPathComponent("未结束的记录.json"))
        folder = defaults.string(forKey: "folder").map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent("课堂字幕")
        course = defaults.string(forKey: "course") ?? ""
        language = SpeechLanguage(rawValue: defaults.string(forKey: "language") ?? "") ?? .english
        input = InputKind(rawValue: defaults.string(forKey: "input") ?? "") ?? .microphone
        showsPreview = defaults.object(forKey: "showsPreview") as? Bool ?? true
        recoverable = TranscriptKeeper.interruptedSession(at: support.appendingPathComponent("未结束的记录.json"))

        keeper.onChange = { [weak self] document in
            DispatchQueue.main.async {
                self?.paragraphs = document.paragraphs
                self?.characterCount = document.characterCount
            }
        }
        keeper.onSave = { [weak self] error in
            DispatchQueue.main.async { self?.reportSave(error) }
        }
        installGlossaries()
        loadModel()
    }

    // MARK: 模型

    private func loadModel() {
        phase = .loading
        let directory = support
        DispatchQueue.global(qos: .userInitiated).async {
            // 自检发现这台 Mac 的张量加速有问题时会留下这个标记，改用普通 Metal。
            if FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("disable-metal-tensor").path)
            {
                setenv("GGML_METAL_TENSOR_DISABLE", "1", 1)
            }
            let result = Result { () throws -> LecturePipeline in
                let model = directory.appendingPathComponent("ggml-large-v3-turbo.bin").path
                guard let voice = Bundle.main.path(forResource: "ggml-silero-v6.2.0", ofType: "bin")
                else { throw EngineError.missingFile("ggml-silero-v6.2.0.bin") }
                let engine = try WhisperEngine(modelPath: model)
                // 先空跑一次，让 Metal 完成预热，这样开始上课时不会卡住。
                _ = try engine.recognize(
                    [Float](repeating: 0, count: 16_000), language: .english, prompt: "",
                    quality: .preview)
                return LecturePipeline(
                    engine: engine, detector: try SileroDetector(modelPath: voice),
                    settings: .init())
            }
            DispatchQueue.main.async { self.finishLoading(result) }
        }
    }

    private func finishLoading(_ result: Result<LecturePipeline, Error>) {
        switch result {
        case .success(let pipeline):
            pipeline.onEvent = { [weak self] event in self?.handle(event) }
            self.pipeline = pipeline
            phase = sessionFile == nil ? .ready : .paused
            status = "可以开始了"
            applySettings()
        case .failure(let error):
            phase = .unavailable
            status = "识别模型没有准备好"
            problem = "\(error.localizedDescription)。请重新运行 build.command 下载模型。"
        }
    }

    /// 在识别队列上回调。
    private func handle(_ event: PipelineEvent) {
        switch event {
        case .segment(let segment):
            keeper.append(segment)
        case .preview(let text):
            keeper.notePending(text)
            DispatchQueue.main.async { self.preview = text }
        case .lag(let seconds):
            DispatchQueue.main.async { self.meter.lag = seconds }
        case .problem(let text):
            DispatchQueue.main.async { self.problem = text }
        }
    }

    // MARK: 开始、暂停、结束

    func toggle() {
        switch phase {
        case .ready, .paused: start()
        case .recording: pause()
        default: break
        }
    }

    private func start() {
        problem = ""
        guard input == .microphone else { return beginListening() }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginListening()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted { self.beginListening() } else { self.explainMicrophone() }
                }
            }
        default:
            explainMicrophone()
        }
    }

    private func explainMicrophone() {
        problem = "没有麦克风权限。请在 系统设置 → 隐私与安全性 → 麦克风 里打开 MacCaption 2，再点一次开始。"
        openPrivacySettings("Privacy_Microphone")
    }

    private func openPrivacySettings(_ page: String) {
        let address = "x-apple.systempreferences:com.apple.preference.security?\(page)"
        guard let url = URL(string: address) else { return }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    private func beginListening() {
        guard let pipeline, phase == .ready || phase == .paused else { return }
        do {
            let glossary = loadGlossary()
            if sessionFile == nil {
                let now = Date()
                let file = try TranscriptKeeper.newFile(in: folder, course: courseName, at: now)
                keeper.begin(course: courseName, at: now, file: file, terms: glossary.terms)
                sessionFile = file
                recordedBefore = 0
                paragraphs = []
                characterCount = 0
                recoverable = nil
            }
            applySettings()
            pipeline.resetDetector()
            try openSource()
        } catch {
            closeSource()
            problem = error.localizedDescription
            return
        }
        phase = .recording
        startedAt = Date()
        silentSince = Date()
        heardSomething = false
        status = "正在记录：\(sessionFile?.lastPathComponent ?? "")"
        // 上课期间不让 Mac 因为没人操作而睡眠，也不让系统给后台程序降速。
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "正在记录课堂")
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func pause() { stopListening { self.phase = .paused; self.status = "已暂停，文字都已保存" } }

    /// 结束这节课。下次开始会新建一个文件。
    func finishLecture() {
        let close = {
            self.keeper.finish()
            let name = self.sessionFile?.lastPathComponent ?? ""
            self.sessionFile = nil
            self.recordedBefore = 0
            self.phase = .ready
            self.status = "已保存：\(name)"
        }
        if phase == .recording { stopListening(close) } else if phase == .paused { close() }
    }

    /// 停止收音，把已经听到的部分全部识别完，再回到主线程。
    private func stopListening(_ completion: @escaping () -> Void) {
        guard phase == .recording, let pipeline else { return completion() }
        closeSource()
        recordedBefore += Date().timeIntervalSince(startedAt)
        phase = .finishing
        status = "正在识别最后一句…"
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        pipeline.flush {
            self.keeper.waitUntilSaved()
            DispatchQueue.main.async {
                self.preview = ""
                self.meter.lag = 0
                completion()
            }
        }
    }

    /// 退出程序前调用：识别并保存完最后一句。
    func prepareToQuit(_ completion: @escaping () -> Void) {
        guard phase == .recording || phase == .paused else { return completion() }
        var done = false
        let finish = {
            guard !done else { return }
            done = true
            completion()
        }
        // 万一卡住，10 秒后也允许退出；没写完的内容下次启动时可以恢复。
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: finish)
        stopListening {
            self.keeper.finish()
            finish()
        }
    }

    /// 释放模型。必须在进程退出前完成，否则 Metal 会报错。
    func releaseModel() {
        closeSource()
        pipeline?.onEvent = nil
        pipeline = nil
    }

    // MARK: 恢复

    func resumeInterrupted() {
        guard let session = recoverable, phase == .ready || phase == .loading else { return }
        keeper.resume(session, terms: loadGlossary().terms)
        sessionFile = URL(fileURLWithPath: session.filePath)
        course = session.document.course
        paragraphs = session.document.paragraphs
        characterCount = session.document.characterCount
        recoverable = nil
        if phase == .ready { phase = .paused }
        status = "已恢复上次的记录，点“继续”接着记"
    }

    func discardInterrupted() {
        recoverable = nil
        try? FileManager.default.removeItem(at: support.appendingPathComponent("未结束的记录.json"))
        status = "上次的文字仍保存在 TXT 里"
    }

    // MARK: 声音输入

    private func openSource() throws {
        let source: AudioSource = input == .microphone ? MicrophoneSource() : SystemAudioSource()
        source.onSamples = { [weak self] samples in self?.receive(samples) }
        source.onInterruption = { [weak self] in self?.reconnect() }
        meterLock.lock()
        latestSamplesAt = Date()
        meterLock.unlock()
        try source.start()
        self.source = source
        openedAt = Date()
    }

    private func closeSource() {
        timer?.invalidate()
        timer = nil
        source?.stop()
        source = nil
        meter.level = 0
    }

    /// 在音频线程上回调。
    private func receive(_ samples: [Float]) {
        var peak: Float = 0
        for value in samples { peak = max(peak, abs(value)) }
        meterLock.lock()
        latestLevel = max(peak, latestLevel * 0.8)
        latestSamplesAt = Date()
        meterLock.unlock()
        pipeline?.feed(samples)
    }

    private func switchInput() {
        stopListening {
            self.phase = .paused
            self.start()
        }
    }

    /// 插拔耳机、切换设备后重新接上，同一节课继续写。
    private func reconnect() {
        guard phase == .recording, !reconnecting else { return }
        reconnecting = true
        source?.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.reconnecting = false
            guard self.phase == .recording else { return }
            do {
                try self.openSource()
                self.problem = ""
            } catch {
                self.problem = "声音输入断开了，正在重试：\(error.localizedDescription)"
            }
        }
    }

    private func tick() {
        meterLock.lock()
        let level = latestLevel, last = latestSamplesAt
        meterLock.unlock()
        meter.level = level
        meter.elapsed = recordedBefore + Date().timeIntervalSince(startedAt)
        if Date().timeIntervalSince(last) > 3 { reconnect() }
        // 刚在系统弹窗里点“允许”时，要重新接一次才会有系统声音。只在最开始两分钟、还没听到任何声音时重试。
        if input == .system, !heardSomething, Date().timeIntervalSince(startedAt) < 120,
            Date().timeIntervalSince(openedAt) > 6
        {
            reconnect()
        }

        let notice =
            input == .microphone
            ? "麦克风没有声音，请检查系统设置里的输入设备。"
            : "没有听到系统声音。请确认正在播放；如果一直没有，请在 系统设置 → 隐私与安全性 → 录屏与系统录音 里允许 MacCaption 2。"
        if level > 0.0002 {
            silentSince = Date()
            heardSomething = true
            if problem == notice { problem = "" }
        } else if Date().timeIntervalSince(silentSince) > 12, problem.isEmpty {
            problem = notice
        }
    }

    // MARK: 设置和术语表

    private var courseName: String {
        let name = course.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "课堂" : name
    }

    private func applySettings() {
        pipeline?.update(
            .init(language: language, glossary: loadGlossary(), showsPreview: showsPreview))
    }

    private var glossaryFolder: URL { folder.appendingPathComponent("术语表") }

    private func glossaryFile(for course: String) -> URL {
        glossaryFolder.appendingPathComponent(TranscriptKeeper.safeName(course) + ".txt")
    }

    private func loadGlossary() -> Glossary {
        Glossary(text: (try? String(contentsOf: glossaryFile(for: courseName), encoding: .utf8)) ?? "")
    }

    /// 第一次使用时放一份示例；已有的文件不会被改动。
    private func installGlossaries() {
        let files = FileManager.default
        try? files.createDirectory(at: glossaryFolder, withIntermediateDirectories: true)
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("术语表"),
            let names = try? files.contentsOfDirectory(atPath: bundled.path)
        {
            for name in names where name.hasSuffix(".txt") {
                let target = glossaryFolder.appendingPathComponent(name)
                if !files.fileExists(atPath: target.path) {
                    try? files.copyItem(at: bundled.appendingPathComponent(name), to: target)
                }
            }
        }
        refreshCourses()
    }

    func refreshCourses() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: glossaryFolder.path)) ?? []
        courses = names.filter { $0.hasSuffix(".txt") }.map { String($0.dropLast(4)) }.sorted()
    }

    func chooseCourse(_ name: String) {
        course = name
        applySettings()
    }

    @MainActor func editGlossary() {
        let file = glossaryFile(for: courseName)
        if !FileManager.default.fileExists(atPath: file.path) {
            let template = """
                # \(courseName) 的术语表：一行一个术语，识别时会优先往这些词上靠。
                # 总是听错的词可以写成“听错的 => 正确的”，例如：
                # to folly gate => Toffoli gate

                """
            try? FileManager.default.createDirectory(
                at: glossaryFolder, withIntermediateDirectories: true)
            try? template.write(to: file, atomically: true, encoding: .utf8)
        }
        refreshCourses()
        NSWorkspace.shared.open(file)
        status = "改完保存，暂停再继续就会生效"
    }

    // MARK: 文件

    private func reportSave(_ error: Error?) {
        if let error {
            problem = "保存失败，文字还在内存里，会自动重试：\(error.localizedDescription)"
        } else if problem.hasPrefix("保存失败") {
            problem = ""
        }
    }

    @MainActor func copyAll() {
        let text = paragraphs.map { paragraph in
            [paragraph.text, paragraph.translation].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        status = "已复制 \(characterCount) 个字符"
    }

    @MainActor func openFolder() {
        if let sessionFile, FileManager.default.fileExists(atPath: sessionFile.path) {
            NSWorkspace.shared.activateFileViewerSelecting([sessionFile])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    @MainActor func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        defaults.set(url.path, forKey: "folder")
        installGlossaries()
        status = "以后的课会保存到：\(url.lastPathComponent)"
    }
}
