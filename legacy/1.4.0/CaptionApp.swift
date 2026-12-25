import Cocoa
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class Recorder: ObservableObject {
    @Published var original = ""
    @Published var reading = "正在查找系统字幕…"
    @Published var report = ""
    @Published var status = "先确认原文，再开始记录。不需要 API Key。"
    @Published var recording = false
    @Published var count = 0
    @Published var selecting = false
    @Published var diagnosing = false
    private let reader = CaptionReader()
    private var transcript = Transcript()
    private var destination: URL?
    private var savedText = ""
    private var task: Task<Void, Never>?

    func run() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let snapshot = await reader.snapshot()
                guard !Task.isCancelled else { return }
                original = snapshot.text
                reading = snapshot.diagnostic
                if recording {
                    transcript.ingest(original)
                    count = transcript.text.count
                    persist()
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    func permission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        status = AXIsProcessTrustedWithOptions(options as CFDictionary)
            ? "权限已开启" : "请在系统隐私设置中允许 MacCaption Gemini 读取界面，再重开应用。"
    }
    func automatic() {
        guard !recording else { return }
        Task { await reader.useAutomatic(); status = "已切换自动查找" }
    }
    func manual() {
        guard !recording, !selecting else { return }
        selecting = true
        Task {
            for n in (1...4).reversed() {
                status = "\(n) 秒后选取，请把鼠标移到系统字幕文字上"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            status = await reader.selectUnderPointer()
            selecting = false
        }
    }
    func diagnose() {
        guard !diagnosing else { return }
        diagnosing = true
        Task { report = await reader.diagnose(); diagnosing = false }
    }
    private func chooseFile() -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        panel.nameFieldStringValue = "课堂字幕_\(date.string(from: Date())).txt"
        panel.title = "选择字幕文本保存位置"
        return panel.runModal() == .OK ? panel.url : nil
    }
    func toggle() {
        if recording { recording = false; persist(); status = "已暂停；文字保留，可继续记录或复制"; return }
        guard !original.isEmpty else { status = "还没读到文字，请先检查原文预览"; return }
        if destination == nil {
            guard let url = chooseFile() else { return }
            destination = url
        }
        transcript.breakSequence()
        transcript.ingest(original)
        count = transcript.text.count
        recording = true
        persist()
    }
    private func persist() {
        guard let destination, savedText != transcript.text else { return }
        do {
            try transcript.text.write(to: destination, atomically: true, encoding: .utf8)
            savedText = transcript.text
            status = "已自动保存 \(count) 字符 · \(destination.lastPathComponent)"
        } catch {
            recording = false
            status = "保存失败，已暂停；文字仍在内存，可复制或另存。\(error.localizedDescription)"
        }
    }
    func saveAs() {
        guard !transcript.text.isEmpty, let url = chooseFile() else { return }
        destination = url; savedText = ""; persist()
    }
    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript.text, forType: .string)
        status = "已复制 \(count) 字符，可粘贴到 GPT 网页或 Word"
    }
    func reveal() { if let destination { NSWorkspace.shared.activateFileViewerSelecting([destination]) } }
}

struct RecorderView: View {
    @ObservedObject var state: Recorder
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("MacCaption · 字幕记录 1.4.0").font(.title2.bold())
                Text("读取系统字幕，积累原文并自动保存为 TXT。无需 API，不调用翻译服务。")
                HStack {
                    Button("辅助功能授权") { state.permission() }
                    Button("打开系统字幕设置") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility?LiveCaptions")!) }
                }
                HStack {
                    Button("自动查找") { state.automatic() }
                    Button(state.selecting ? "选取中…" : "手动选取（4 秒）") { state.manual() }
                }.disabled(state.recording || state.selecting)
                Text(state.reading).font(.caption).textSelection(.enabled)
                Text("当前原文预览").font(.headline)
                ScrollView { Text(state.original.isEmpty ? "等待系统字幕…" : state.original).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .padding(10).frame(height: 190).background(Color.gray.opacity(0.08)).cornerRadius(8)
                HStack {
                    Button(state.recording ? "暂停记录" : "开始 / 继续记录") { state.toggle() }.buttonStyle(.borderedProminent).disabled(state.selecting)
                    Button("复制全部") { state.copy() }.disabled(state.count == 0)
                    Button("另存 TXT") { state.saveAs() }.disabled(state.count == 0)
                    Button("显示文件") { state.reveal() }.disabled(state.count == 0)
                }
                Text("累计 \(state.count) 字符 · \(state.recording ? "记录中" : "未记录 / 已暂停")").bold()
                Text(state.status).textSelection(.enabled)
                Text("首次开始时选择文件；每次文字变化会自动保存。关闭窗口仍会记录，退出应用才停止。系统字幕识别错误、滚动过快或文本改写可能造成漏字或重复；请勿视为完整逐字稿。暂停后继续可能重复当时可见的一小段字幕。")
                    .font(.caption).foregroundColor(.secondary)
                Button(state.diagnosing ? "诊断中…" : "诊断字幕窗口") { state.diagnose() }.disabled(state.diagnosing)
                Text(state.report).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            }.padding(24)
        }.frame(width: 720, height: 650).onAppear { state.run() }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let state = Recorder()
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let app = NSMenu(); item.submenu = app
        app.addItem(withTitle: "退出 MacCaption", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: ""); menu.addItem(editItem)
        let edit = NSMenu(title: "编辑"); editItem.submenu = edit
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 650), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "MacCaption 字幕记录 1.4.0"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RecorderView(state: state))
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil); return true
    }
}

@main struct Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = Delegate(); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
