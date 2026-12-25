import AppKit
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = LectureRecorder()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMenu()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        window.title = "MacCaption 2"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: LectureView(state: state) { [weak window] floats in
                window?.level = floats ? .floating : .normal
            })
        window.center()
        window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 关掉窗口后继续记录；点程序坞图标可以重新打开窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) { state.refreshCourses() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        state.prepareToQuit {
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.releaseModel()
        UserDefaults.standard.synchronize()
        // 文件都已写完。直接退出，跳过识别库在进程末尾的清理，避免弹出“意外退出”。
        _exit(0)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let app = NSMenu()
        appItem.submenu = app
        app.addItem(
            withTitle: "隐藏 MacCaption 2", action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(
            withTitle: "退出 MacCaption 2", action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q")

        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        menu.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        editItem.submenu = edit
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        menu.addItem(windowItem)
        let windows = NSMenu(title: "窗口")
        windowItem.submenu = windows
        windows.addItem(
            withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(
            withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        return menu
    }
}

@main struct Main {
    @MainActor static func main() {
        if let code = SelfTest.runIfRequested(CommandLine.arguments) { exit(code) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
