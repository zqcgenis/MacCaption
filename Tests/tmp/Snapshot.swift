import AppKit
import AVFoundation
import SwiftUI

// 临时检查：在真正的 macOS 上启动总控和界面，截图，并试着打开两种声音输入。
@main struct Snapshot {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let state = LectureRecorder()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: LectureView(state: state) { _ in })
        window.makeKeyAndOrderFront(nil)
        func shot(_ name: String) {
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            let data = rep.representation(using: .png, properties: [:])!
            print("PNG-BEGIN \(name)")
            print(data.base64EncodedString(options: .lineLength76Characters))
            print("PNG-END \(name)")
        }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        wait(1.5)
        print("启动：\(state.phase) · \(state.status) · 可恢复：\(state.recoverable != nil)")
        shot("start")
        var waited = 0.0
        while state.phase == .loading, waited < 240 { wait(1); waited += 1 }
        print("载入后：\(state.phase) · \(state.status) · \(state.problem) · 用时 \(waited) 秒 · 课程 \(state.courses)")
        state.resumeInterrupted()
        wait(1.5)
        print("恢复后：\(state.phase) · \(state.paragraphs.count) 段 · \(state.status)")
        shot("resumed")
        for (name, source) in [("麦克风", MicrophoneSource() as AudioSource), ("系统声音", SystemAudioSource() as AudioSource)] {
            var received = 0
            source.onSamples = { received += $0.count }
            do { try source.start(); wait(2); source.stop(); print("\(name)：启动成功，2 秒内收到 \(received) 个采样") } catch { print("\(name)：\(error.localizedDescription)") }
        }
        state.finishLecture()
        wait(1)
        print("结束后：\(state.phase) · \(state.status)")
        var finished = false
        state.prepareToQuit { finished = true }
        wait(0.5)
        state.releaseModel()
        print("退出前处理完成：\(finished)")
        fflush(stdout)
        _exit(0)
    }
}
