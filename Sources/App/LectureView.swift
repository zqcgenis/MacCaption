import SwiftUI

struct LectureView: View {
    @ObservedObject var state: LectureRecorder
    @AppStorage("fontSize") private var fontSize = 15.0
    @AppStorage("followsLatest") private var followsLatest = true
    @AppStorage("floats") private var floats = false
    let setFloating: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let session = state.recoverable { recovery(session) }
            settings
            controls
            if !state.problem.isEmpty {
                Label(state.problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            transcript
            footer
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 440)
        .onAppear { setFloating(floats) }
    }

    // MARK: 上次意外退出

    private func recovery(_ session: SavedSession) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("上次的记录没有正常结束").font(.headline)
                Text("\(session.document.course) · \(session.document.characterCount) 个字符，已保存在 TXT 里")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("接着记") { state.resumeInterrupted() }.buttonStyle(.borderedProminent)
            Button("不用了") { state.discardInterrupted() }
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: 设置

    private var settings: some View {
        HStack(spacing: 12) {
            TextField("课程名", text: $state.course)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 130, maxWidth: 220)
                .disabled(!canStartNewLecture)
            Menu("选择") {
                ForEach(state.courses, id: \.self) { name in
                    Button(name) { state.chooseCourse(name) }
                }
            }
            .frame(width: 76)
            .disabled(!canStartNewLecture || state.courses.isEmpty)
            Picker("语言", selection: $state.language) {
                ForEach(SpeechLanguage.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Picker("声音", selection: $state.input) {
                ForEach(InputKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(state.phase == .finishing)
            Spacer(minLength: 0)
        }
    }

    private var canStartNewLecture: Bool {
        state.phase == .ready || state.phase == .loading || state.phase == .unavailable
    }

    // MARK: 开始和暂停

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                state.toggle()
            } label: {
                Label(mainTitle, systemImage: state.phase == .recording ? "pause.fill" : "mic.fill")
                    .frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(![.ready, .recording, .paused].contains(state.phase))

            if state.phase == .recording || state.phase == .paused {
                Button("结束这节课") { state.finishLecture() }.controlSize(.large)
            }
            if state.phase == .recording { MeterView(meter: state.meter) }
            Spacer(minLength: 0)
            Text(state.status).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private var mainTitle: String {
        switch state.phase {
        case .loading: return "正在载入"
        case .recording: return "暂停"
        case .paused: return "继续"
        case .finishing: return "正在收尾"
        case .ready, .unavailable: return "开始"
        }
    }

    // MARK: 文稿

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if state.paragraphs.isEmpty, state.preview.isEmpty {
                        Text("开始后，识别出的文字会显示在这里。灰色的字还没定稿，会随着后面的话自动修正。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(state.paragraphs) { ParagraphView(paragraph: $0, fontSize: fontSize) }
                    if !state.preview.isEmpty {
                        Text(state.preview).font(.system(size: fontSize)).foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("latest")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .onChange(of: state.characterCount) { scroll(proxy) }
            .onChange(of: state.preview) { scroll(proxy) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        if followsLatest { proxy.scrollTo("latest", anchor: .bottom) }
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 12) {
            Button("复制全部") { state.copyAll() }.disabled(state.paragraphs.isEmpty)
            Button("打开文件夹") { state.openFolder() }
            Button("编辑术语表") { state.editGlossary() }
            Spacer(minLength: 0)
            Text("\(state.characterCount) 个字符").foregroundStyle(.secondary).monospacedDigit()
            Menu("显示") {
                Toggle("跟随最新文字", isOn: $followsLatest)
                Toggle("窗口置顶", isOn: $floats)
                Toggle("显示还没定稿的文字", isOn: $state.showsPreview)
                Divider()
                Button("放大文字") { fontSize = min(28, fontSize + 1) }
                Button("缩小文字") { fontSize = max(11, fontSize - 1) }
                Divider()
                Button("更改保存位置…") { state.chooseFolder() }.disabled(!canStartNewLecture)
            }
            .frame(width: 76)
        }
        .onChange(of: floats) { setFloating(floats) }
    }
}

private struct ParagraphView: View {
    let paragraph: Paragraph
    let fontSize: Double

    private static let clock = TranscriptDocument.formatter("HH:mm:ss")

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.clock.string(from: paragraph.time))
                .font(.caption).monospacedDigit().foregroundStyle(.tertiary)
            Text(paragraph.text).font(.system(size: fontSize)).textSelection(.enabled)
            if let translation = paragraph.translation {
                Text(translation).font(.system(size: fontSize)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}

private struct MeterView: View {
    @ObservedObject var meter: MeterModel

    var body: some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(min(1, meter.level.squareRoot())))
                .progressViewStyle(.linear)
                .frame(width: 90)
                .help("音量：老师说话时应该明显跳动")
            Text(Self.duration(meter.elapsed)).monospacedDigit()
            Text(String(format: "延迟 %.0f 秒", meter.lag)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }
}
