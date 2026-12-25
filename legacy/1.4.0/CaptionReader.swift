import ApplicationServices
import Cocoa

/// 1.3.0 读取版（本次只做前两项：系统字幕本身 + 权限/窗口/持续原文）。
/// Gemini 代码原样保留、暂不接通，先证明原文能持续读到再说。
///
/// 相对 1.2.0 的改动，全部针对“读不到”且无法定位断点的问题：
/// 1) 不再只认 AXLiveCaptionsWindow + AXOpaqueProviderList 两个未经证实
/// 的固定标识。改为枚举全部应用窗口、按标题/标识/进程名打分，
/// 并用 diagnose() 把枚举结果和选中窗口的 AX 结构原样打出来。
/// Apple 没有公开 Live Captions 的 AX 标识或进程名，所以这里的
/// 匹配规则只是候选启发式，诊断输出才是验证它们的依据。
/// 2) 匹配不到字幕列表时不再直接失败，改为整窗文本回退读取。
/// 3) 根窗口失效（字幕窗口重建/隐藏再出现）时清除旧元素并重新发现，
/// 避免 1.2.0 那种“一直读旧窗口、一直失败”的死循环。
/// 4) 手动选取沿 AXParent 链上溯到所属窗口再整窗读，而不是只保存
/// 鼠标命中的单行元素（那样下一行更新就读不到了）。
/// 5) 单元素 AX 超时从 0.05 秒放宽到 0.15 秒，整窗读取上限 1.2 秒。
/// 6) 正文同时尝试 kAXValue、富文本值、kAXTitle、AXDescription，
/// 因为不同 macOS 版本里字幕正文可能挂在其中任意一项上。
/// 7) 读取步骤用前缀区分：权限 / 未找到窗口 / 找到窗口无文字 /
/// 已读到文字，失败时能直接说断在哪一步。

struct CaptionSnapshot {
  let text: String
  let diagnostic: String
}

struct WindowCandidate {
  let appName: String
  let bundleId: String
  let pid: pid_t
  let title: String
  let identifier: String
  let role: String
  let subrole: String
  let score: Int
  let reason: String
  let window: AXUIElement
}

final class CaptionReader: @unchecked Sendable {
  private let queue = DispatchQueue(label: "caption.accessibility")
  private var root: AXUIElement?
  private var rootDescription = ""
  private var automatic = true
  private var lastSearch = Date.distantPast
  private var consecutiveEmpty = 0
  private var nextSearchIndex = 0

  private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
      return nil
    }
    return value
  }

  private func stringAttribute(_ element: AXUIElement, _ name: String) -> String {
    (attribute(element, name) as? String) ?? ""
  }

  private func setTimeout(_ element: AXUIElement, _ seconds: Float) {
    AXUIElementSetMessagingTimeout(element, seconds)
  }

  // MARK: - 枚举与打分

  private func scoreWindow(app: NSRunningApplication, window: AXUIElement) -> WindowCandidate {
    setTimeout(window, 0.15)
    let title = stringAttribute(window, kAXTitleAttribute as String)
    let identifier = stringAttribute(window, kAXIdentifierAttribute as String)
    let role = stringAttribute(window, kAXRoleAttribute as String)
    let subrole = stringAttribute(window, kAXSubroleAttribute as String)
    let appName = app.localizedName ?? ""
    let bundleId = app.bundleIdentifier ?? ""
    var score = 0
    var reasons: [String] = []
    if identifier == "AXLiveCaptionsWindow" {
      score += 100
      reasons.append("标识=AXLiveCaptionsWindow（旧代码的猜测，本版只是其中一项加分）")
    }
    if identifier.lowercased().contains("livecaption") {
      score += 80
      reasons.append("标识含 livecaption")
    }
    if bundleId.lowercased().contains("livecaption") {
      score += 80
      reasons.append("进程 Bundle ID 含 livecaption")
    }
    let captionTitles = [
      "live caption", "live captions", "实时字幕", "live-untertitel", "live untertitel",
      "live-untertiteln",
    ]
    if captionTitles.contains(where: { title.lowercased().contains($0) }) {
      score += 70
      reasons.append("标题含字幕")
    }
    if appName.lowercased().contains("live caption") {
      score += 60
      reasons.append("应用名含 Live Caption")
    }
    if role != "AXWindow" { score = 0 }
    return WindowCandidate(
      appName: appName, bundleId: bundleId, pid: app.processIdentifier,
      title: title, identifier: identifier, role: role, subrole: subrole,
      score: score, reason: reasons.joined(separator: "、"), window: window)
  }

  private func enumerateWindows(deadline: Date) -> [WindowCandidate] {
    var candidates: [WindowCandidate] = []
    let applications = NSWorkspace.shared.runningApplications.filter {
      $0.processIdentifier != getpid()
    }
    guard !applications.isEmpty else { return [] }
    let start = nextSearchIndex % applications.count
    for offset in 0..<applications.count {
      guard Date() < deadline else { break }
      let index = (start + offset) % applications.count
      nextSearchIndex = (index + 1) % applications.count
      let app = applications[index]
      let application = AXUIElementCreateApplication(app.processIdentifier)
      setTimeout(application, 0.15)
      let windows = attribute(application, kAXWindowsAttribute as String) as? [AXUIElement] ?? []
      for window in windows {
        guard Date() < deadline else { break }
        candidates.append(scoreWindow(app: app, window: window))
      }
    }
    return candidates
  }

  private func discoverWindow() -> WindowCandidate? {
    let deadline = Date().addingTimeInterval(2.5)
    let candidates = enumerateWindows(deadline: deadline)
    // 只接受正分候选；零分窗口一律不读，避免读到无关窗口凑结果。
    return candidates.filter { $0.score > 0 }.sorted { $0.score > $1.score }.first
  }

  // MARK: - 诊断：把实际进程和 AX 结构打出来

  func diagnose() async -> String {
    await withCheckedContinuation { continuation in
      queue.async {
        var lines: [String] = []
        if !AXIsProcessTrusted() {
          lines.append("第1步未通过：未授予辅助功能。")
          lines.append(
            "去系统设置 → 隐私与安全性 → 辅助功能（新系统可能显示为“设备控制和数据访问”）→ 打开 MacCaption Gemini，授权后请完全退出再重开应用。")
          lines.append("注意：这是临时签名应用，重编译后 macOS 可能把它当成新应用，需要重新授权。")
          continuation.resume(returning: lines.joined(separator: "\n"))
          return
        }
        lines.append("第1步通过：已授予辅助功能。")
        let deadline = Date().addingTimeInterval(4)
        let candidates = self.enumerateWindows(deadline: deadline)
        lines.append("第2步共 \(candidates.count) 个窗口（不含本应用）。按分数从高到低列出前 12 个：")
        let ranked = candidates.sorted { $0.score > $1.score }
        for candidate in ranked.prefix(12) {
          lines.append(
            " 分数 \(candidate.score) · \(candidate.appName)（\(candidate.bundleId)，pid \(candidate.pid)）· 标题“\(candidate.title)”· 标识“\(candidate.identifier)”· \(candidate.role)/\(candidate.subrole)\(candidate.reason.isEmpty ? "": " · \(candidate.reason)")"
          )
        }
        let manualTarget = self.automatic ? nil : self.root
        if manualTarget == nil && (ranked.isEmpty || ranked.first?.score == 0) {
          lines.append("第2步没有疑似实时字幕窗口，断在“找窗口”这一步。")
          lines.append(
            "请先核对：① 系统设置 → 辅助功能 → 实时字幕已开启；② 菜单栏字幕图标 → 音源选“电脑音频”；③ 勾选“在屏幕上保持显示”（Keep Onscreen）；④ 正在播放德语音频，且系统字幕窗口里肉眼已能看到德语文字。"
          )
          lines.append("本次限时扫描没有找到匹配窗口，不能据此断定 AX 不可行。请重试或手动选取字幕后再次诊断。")
          continuation.resume(returning: lines.joined(separator: "\n"))
          return
        }
        guard let diagnosticTarget = manualTarget ?? ranked.first?.window else {
          continuation.resume(returning: lines.joined(separator: "\n"))
          return
        }
        lines.append(
          "第2步诊断目标：" + (manualTarget != nil ? self.rootDescription : "自动匹配候选，请核对是否为系统字幕"))
        // 倾倒选中窗口的 AX 结构：角色 / 子角色 / 标题或值，限深 3 层、60 行。
        // 哪一项真正装着字幕正文，从这里就能看出来。
        lines.append("第3步（角色 / 子角色 / 标题或值）：")
        var pending: [(AXUIElement, Int)] = [(diagnosticTarget, 0)]
        var visited: [AXUIElement] = []
        var dumped = 0
        let dumpDeadline = Date().addingTimeInterval(1.5)
        while let (element, depth) = pending.popLast(), dumped < 60, Date() < dumpDeadline {
          guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
          visited.append(element)
          self.setTimeout(element, 0.15)
          let role = self.stringAttribute(element, kAXRoleAttribute as String)
          let subrole = self.stringAttribute(element, kAXSubroleAttribute as String)
          let title = self.stringAttribute(element, kAXTitleAttribute as String)
          let value = self.stringAttribute(element, kAXValueAttribute as String)
          let desc = self.stringAttribute(element, "AXDescription")
          let shown = title.isEmpty ? (value.isEmpty ? desc : value) : title
          if !role.isEmpty || !shown.isEmpty {
            let indent = String(repeating: "  ", count: depth)
            let shownText = shown.isEmpty ? "" : "“" + String(shown.prefix(80)) + "”"
            lines.append("  " + indent + role + "/" + subrole + " " + shownText)
            dumped += 1
          }
          if depth < 3 {
            let children =
              self.attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
            pending.append(contentsOf: children.reversed().map { ($0, depth + 1) })
          }
        }
        lines.append(
          "第4步把这段诊断全文发回来：若“选中”窗口是对的但原文预览为空，说明文字节点不在上述结构里，需要按这里的实际角色/子角色/属性调整读取；若“选中”窗口根本不是字幕窗口，请用“手动选取”点字幕文字，再跑一次诊断。"
        )
        continuation.resume(returning: lines.joined(separator: "\n"))
      }
    }
  }

  // MARK: - 模式切换

  func useAutomatic() async {
    await withCheckedContinuation { continuation in
      queue.async {
        self.automatic = true
        self.root = nil
        self.rootDescription = ""
        self.lastSearch = .distantPast
        self.consecutiveEmpty = 0
        continuation.resume()
      }
    }
  }

  private func windowForElement(_ element: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<20 {
      guard let node = current else { return nil }
      setTimeout(node, 0.15)
      if stringAttribute(node, kAXRoleAttribute as String) == "AXWindow" { return node }
      guard let parent = attribute(node, "AXParent") else { return nil }
      guard CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
      current = (parent as! AXUIElement)
    }
    return nil
  }

  func selectUnderPointer() async -> String {
    await withCheckedContinuation { continuation in
      queue.async {
        self.root = nil
        self.rootDescription = ""
        self.automatic = false
        self.consecutiveEmpty = 0
        guard AXIsProcessTrusted() else {
          continuation.resume(returning: "权限：未授予辅助功能，请点辅助功能授权")
          return
        }
        guard let point = CGEvent(source: nil)?.location else {
          continuation.resume(returning: "读取：无法读取鼠标位置")
          return
        }
        let system = AXUIElementCreateSystemWide()
        self.setTimeout(system, 0.2)
        var hit: AXUIElement?
        guard
          AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
            == .success,
          let hit = hit
        else {
          continuation.resume(returning: "读取：未选中可读取元素；请重新选取或使用自动查找")
          return
        }
        var processID: pid_t = 0
        AXUIElementGetPid(hit, &processID)
        guard processID != getpid() else {
          continuation.resume(returning: "读取：选中了 MacCaption 自己；请将鼠标移到系统字幕文字上")
          return
        }
        if let window = self.windowForElement(hit) {
          self.root = window
          let title = self.stringAttribute(window, kAXTitleAttribute as String)
          self.rootDescription = title.isEmpty ? "手动选取的窗口" : "手动选取的窗口“\(title)”"
          continuation.resume(returning: "已手动选取窗口（整窗读取）；先核对原文预览，再开始翻译")
        } else {
          self.root = hit
          self.rootDescription = "手动选取的元素（未找到所属窗口）"
          continuation.resume(returning: "已手动选取元素；若原文预览不更新，请改用自动查找或重新选取")
        }
      }
    }
  }

  // MARK: - 文本读取

  private func findCaptionList(_ window: AXUIElement) -> AXUIElement? {
    var pending = [window]
    var visited: [AXUIElement] = []
    let deadline = Date().addingTimeInterval(1.0)
    while let element = pending.popLast(), visited.count < 300, Date() < deadline {
      guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
      visited.append(element)
      setTimeout(element, 0.15)
      if stringAttribute(element, kAXSubroleAttribute as String) == "AXOpaqueProviderList" {
        return element
      }
      let children = attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
      pending.append(contentsOf: children.reversed())
    }
    return nil
  }

  private func extractText(from target: AXUIElement) -> [String] {
    var pending = [target]
    var visited: [AXUIElement] = []
    var lines: [String] = []
    let deadline = Date().addingTimeInterval(1.2)
    let excludedRoles = [
      "AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXMenuButton", "AXPopUpButton",
      "AXToolbar", "AXMenu", "AXMenuItem",
    ]
    while let element = pending.popLast(), visited.count < 600, Date() < deadline {
      guard !visited.contains(where: { CFEqual($0, element) }) else { continue }
      visited.append(element)
      setTimeout(element, 0.15)
      let role = stringAttribute(element, kAXRoleAttribute as String)
      guard !excludedRoles.contains(role) else { continue }
      var text = ""
      if let value = attribute(element, kAXValueAttribute as String) {
        text = (value as? String) ?? (value as? NSAttributedString)?.string ?? ""
      }
      if text.isEmpty, ["AXStaticText", "AXTextArea", "AXTextField", "AXGroup"].contains(role) {
        text = stringAttribute(element, kAXTitleAttribute as String)
      }
      if text.isEmpty {
        text = stringAttribute(element, "AXDescription")
      }
      let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleaned.isEmpty {
        // 叶子文本节点收下后不再下钻；容器节点即使有值也继续下钻，
        // 避免只读到旧汇总而漏掉新行。
        if ["AXStaticText", "AXTextArea", "AXTextField"].contains(role) {
          if lines.last != cleaned { lines.append(cleaned) }
          continue
        }
        if lines.last != cleaned { lines.append(cleaned) }
      }
      let children = attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
      pending.append(contentsOf: children.reversed())
    }
    // ASR 中间结果常是最终句子的前缀（“Guten”→“Guten Tag”），
    // 去掉被下一行包含的前缀行，避免同一句话出现两次。
    var deduped: [String] = []
    for (index, line) in lines.enumerated() {
      if index + 1 < lines.count, lines[index + 1].hasPrefix(line), lines[index + 1] != line {
        continue
      }
      deduped.append(line)
    }
    return deduped
  }

  private func rootIsAlive(_ window: AXUIElement) -> Bool {
    setTimeout(window, 0.15)
    return stringAttribute(window, kAXRoleAttribute as String) == "AXWindow"
  }

  func snapshot() async -> CaptionSnapshot {
    await withCheckedContinuation { continuation in
      queue.async {
        func finish(_ diagnostic: String, _ text: String = "") {
          continuation.resume(returning: CaptionSnapshot(text: text, diagnostic: diagnostic))
        }
        guard AXIsProcessTrusted() else {
          self.root = nil
          finish("权限：未授予辅助功能：系统设置 → 隐私与安全性 → 辅助功能 → 允许 MacCaption Gemini，授权后请重开应用")
          return
        }
        if self.automatic {
          if let window = self.root, !self.rootIsAlive(window) {
            self.root = nil
            self.rootDescription = ""
          }
          if self.root == nil, Date().timeIntervalSince(self.lastSearch) >= 3 {
            self.lastSearch = Date()
            if let found = self.discoverWindow() {
              self.root = found.window
              self.rootDescription = "自动：\(found.appName) · “\(found.title)”（\(found.reason)）"
            }
          }
        }
        guard let root = self.root else {
          finish(
            self.automatic
              ? "未找到窗口：未找到系统实时字幕窗口：请开启 macOS 实时字幕，显示窗口并选择电脑音频，点“诊断字幕窗口”查看枚举结果。程序会自动重试。"
              : "未找到窗口：尚未选中字幕内容：请重新手动选取，或点击自动查找系统字幕")
          return
        }
        let target: AXUIElement
        var viaList = false
        if self.automatic, let list = self.findCaptionList(root) {
          target = list
          viaList = true
        } else {
          target = root
        }
        let lines = self.extractText(from: target)
        let text = lines.joined(separator: "\n")
        if text.isEmpty {
          self.consecutiveEmpty += 1
          if self.consecutiveEmpty >= 5 {
            self.root = nil
            self.rootDescription = ""
            self.lastSearch = .distantPast
            self.consecutiveEmpty = 0
          }
          finish(
            "找到窗口无文字：已定位\(self.rootDescription.isEmpty ? "字幕内容": self.rootDescription)，但文字为空或暂不可访问：确认系统字幕里已有德语，音源为电脑音频，Zoom 正在播放声音；也可点“诊断字幕窗口”核对结构"
          )
          return
        }
        self.consecutiveEmpty = 0
        let mode = self.automatic ? (viaList ? "自动读取（字幕列表）" : "自动读取（整窗回退）") : "手动读取（整窗）"
        finish("已读到文字：\(mode) · \(self.rootDescription) · \(text.count) 字符，请核对原文", text)
      }
    }
  }
}
