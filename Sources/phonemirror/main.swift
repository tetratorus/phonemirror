import AppKit
import Foundation
import LightpinkyCore
import PhoneMirrorKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private enum PauseReason {
    case user
    case external
    case locked
    case taken(String)
  }

  private let session: PhoneSession
  private var window: NSWindow!
  private var mirrorView: MirrorView!
  private var statusDot: NSView!
  private var statusLabel: NSTextField!
  private var healthTimer: Timer?
  private var streamRunning = false
  private var locked = false
  private var isResetting = false
  private var pauseReason: PauseReason?
  private var lastFrameAt = 0.0
  private var lastFPS = 0.0
  private var activeOp: (label: String, startedAt: Double)?
  private var errorBanner: (text: String, until: Double)?
  private var zoom: CGFloat = max(0.4, min(2.5, CGFloat(UserDefaults.standard.double(forKey: "zoom")).nonZero ?? 1))

  override init() {
    let env = ProcessInfo.processInfo.environment
    if let still = env["PHONEMIRROR_STILL"] {
      let orientation = env["PHONEMIRROR_STILL_ORIENTATION"] ?? "rot0"
      session = PhoneSession { try StillLink(path: still, orientation: orientation) }
    } else {
      session = PhoneSession { try LightpinkyLink() }
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.mainMenu = makeMenu()
    setupWindow()
    startStreaming()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  func applicationWillTerminate(_ notification: Notification) {
    healthTimer?.invalidate()
    streamRunning = false
    session.shutdown()
  }

  // MARK: Menus

  private func makeMenu() -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [NSMenuItem]) {
      let holder = NSMenuItem()
      let menu = NSMenu(title: title)
      items.forEach(menu.addItem)
      holder.submenu = menu
      main.addItem(holder)
    }
    func item(_ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command,
              target: AnyObject? = nil) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = mods
      item.target = target ?? self
      return item
    }
    submenu("PhoneMirror", [
      item("Hide PhoneMirror", #selector(NSApplication.hide(_:)), "h", target: NSApp),
      .separator(),
      item("Quit PhoneMirror", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
    ])
    // No Edit menu: Command shortcuts other than these go to the phone.
    submenu("View", [
      item("Home Screen", #selector(pressHome), "1"),
      item("App Switcher", #selector(appSwitcher), "2"),
      item("Spotlight", #selector(spotlight), "3"),
      .separator(),
      item("Larger", #selector(larger), "="),
      item("Actual Size", #selector(actualSize), "0"),
      item("Smaller", #selector(smaller), "-"),
    ])
    submenu("iPhone", [
      item("Unlock", #selector(unlock), "u"),
      item("Lock", #selector(pressLock), "l"),
      item("Pause / Resume", #selector(togglePause), "p"),
      item("Take Over Stream", #selector(takeOver), "p", [.command, .shift]),
      .separator(),
      item("Reset Tunnel…", #selector(hardResetTunnel), "r", [.command, .shift]),
    ])
    submenu("Window", [
      item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", target: NSNull()),
      item("Close", #selector(NSWindow.performClose(_:)), "w", target: NSNull()),
    ])
    for menu in main.items.compactMap(\.submenu) {
      for entry in menu.items where entry.target is NSNull { entry.target = nil }
    }
    return main
  }

  // MARK: Window

  private func setupWindow() {
    let rect = NSRect(x: 200, y: 120, width: 402, height: 874)
    window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                      backing: .buffered, defer: false)
    window.title = "iPhone"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.backgroundColor = .black
    window.appearance = NSAppearance(named: .darkAqua)
    window.delegate = self
    window.contentAspectRatio = rect.size
    window.setFrameAutosaveName("PhoneMirror")
    // Like iPhone Mirroring, the window keeps the phone's size and shape; no full screen.
    window.collectionBehavior.insert(.fullScreenNone)

    statusDot = NSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
    statusDot.wantsLayer = true
    statusDot.layer?.cornerRadius = 3.5
    statusDot.layer?.backgroundColor = NSColor.systemYellow.cgColor
    statusDot.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusDot.widthAnchor.constraint(equalToConstant: 7),
      statusDot.heightAnchor.constraint(equalToConstant: 7),
    ])

    statusLabel = NSTextField(labelWithString: "Connecting…")
    statusLabel.font = .systemFont(ofSize: 11)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!
      let button = NSButton(image: image, target: self, action: action)
      button.isBordered = false
      button.toolTip = tip
      button.contentTintColor = .secondaryLabelColor
      return button
    }
    let statusGroup = NSStackView(views: [statusDot, statusLabel])
    statusGroup.spacing = 5
    statusGroup.alignment = .centerY
    let bar = NSStackView(views: [
      statusGroup,
      button("house", "Home Screen (⌘1)", #selector(pressHome)),
      button("square.stack", "App Switcher (⌘2)", #selector(appSwitcher)),
      button("magnifyingglass", "Spotlight (⌘3)", #selector(spotlight)),
    ])
    bar.spacing = 10
    bar.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
    bar.frame = NSRect(x: 0, y: 0, width: 290, height: 28)
    let accessory = NSTitlebarAccessoryViewController()
    accessory.view = bar
    accessory.layoutAttribute = .trailing
    window.addTitlebarAccessoryViewController(accessory)

    healthTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      guard let self else { return }
      if self.isExternallyPaused() {
        if case .external? = self.pauseReason { return }
        self.activeOp = nil
        self.errorBanner = nil
        self.pause(reason: .external)
      } else if case .external? = self.pauseReason {
        self.resume()
      }
      self.refreshStatusUI()
    }

    mirrorView = MirrorView(frame: NSRect(origin: .zero, size: rect.size))
    mirrorView.autoresizingMask = [.width, .height]
    wireInput()
    window.contentView = mirrorView
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(mirrorView)
    NSApp.activate(ignoringOtherApps: true)
  }

  private var actualPoints: CGSize {
    let screen = mirrorView.screenSize
    return screen.width > 0 ? Geometry.points(forPixels: screen) : CGSize(width: 402, height: 874)
  }

  /// Sizes the window to the phone's point size times `zoom`, keeping its top-left corner,
  /// shrunk and moved as needed to stay on the screen.
  private func fitWindow() {
    let points = actualPoints
    var size = NSSize(width: points.width * zoom, height: points.height * zoom)
    window.contentAspectRatio = points
    let chrome = window.frameRect(forContentRect: .zero).size
    if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
      let fit = min(1, (visible.width - chrome.width) / size.width, (visible.height - chrome.height) / size.height)
      size = NSSize(width: size.width * fit, height: size.height * fit)
    }
    var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: size.width.rounded(), height: size.height.rounded())))
    frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
    if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
      frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
      frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
    }
    window.setFrame(frame, display: true, animate: false)
  }

  private func setZoom(_ value: CGFloat) {
    zoom = max(0.4, min(2.5, value))
    UserDefaults.standard.set(Double(zoom), forKey: "zoom")
    fitWindow()
  }

  @objc private func larger() { setZoom(zoom * 1.15) }
  @objc private func smaller() { setZoom(zoom / 1.15) }
  @objc private func actualSize() { setZoom(1) }

  func windowDidEndLiveResize(_ notification: Notification) {
    guard let content = window.contentView, actualPoints.width > 0 else { return }
    zoom = content.bounds.width / actualPoints.width
    UserDefaults.standard.set(Double(zoom), forKey: "zoom")
  }

  // MARK: Input

  private func showError(_ text: String, hold: Double = 10) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.activeOp = nil
      self.errorBanner = (text, ProcessInfo.processInfo.systemUptime + hold)
      self.refreshStatusUI()
    }
  }

  private func beginOp(_ label: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.errorBanner = nil
      self.activeOp = (label, ProcessInfo.processInfo.systemUptime)
      self.refreshStatusUI()
    }
  }

  private func endOp() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.activeOp = nil
      self.refreshStatusUI()
    }
  }

  private func refreshStatusUI() {
    let now = ProcessInfo.processInfo.systemUptime
    let color: NSColor
    let text: String
    let tip: String

    if let op = activeOp {
      let elapsed = Int((now - op.startedAt).rounded(.down))
      color = .systemYellow
      text = elapsed >= 1 ? "\(op.label) \(elapsed)s" : op.label
      tip = "\(op.label) (running for \(elapsed)s)"
    } else if let err = errorBanner, now < err.until {
      color = .systemRed
      text = err.text
      tip = "\(err.text)\nTip: ⇧⌘R Reset Tunnel"
    } else if mirrorView.paused {
      switch pauseReason {
      case .external:
        color = .systemGray
        text = "Paused by aip"
        tip = "Use aip resume on this Mac or aip override to take ownership."
      case .user:
        color = .systemGray
        text = "Paused · ⌘P or click"
        tip = "Stream paused so another Mac can use the phone. Press ⌘P or click to resume."
      case .taken(let detail):
        color = .systemOrange
        text = "In use elsewhere · click"
        tip = "\(detail)\nPause the other Mac first, then click or press ⌘P to reconnect."
      case .locked, nil:
        color = .systemGray
        text = "Locked · ⌘U to unlock"
        tip = "Display stream paused so the phone can sleep. Click to wake, ⌘U to unlock."
      }
    } else if lastFrameAt == 0 {
      color = .systemYellow
      text = "Connecting…"
      tip = "Waiting for first video frame from CoreDevice."
    } else {
      let age = now - lastFrameAt
      if age >= 8 {
        color = .systemRed
        text = String(format: "Stalled %.0fs · ⇧⌘R", age)
        tip = String(format: "No video frame for %.1fs. Press ⇧⌘R to reset the CoreDevice tunnel.", age)
      } else if age >= 2 {
        color = .systemYellow
        text = String(format: "Stalled %.0fs · ⇧⌘R", age)
        tip = String(format: "No video frame for %.1fs. Waiting for stream or press ⇧⌘R to reset tunnel.", age)
      } else if locked {
        color = .systemGreen
        text = String(format: "Locked · %.0f fps · ⌘U", lastFPS)
        tip = String(format: "Stream live (%.1f fps). Press ⌘U to unlock, or Return + type passcode.", lastFPS)
      } else {
        color = .systemGreen
        text = String(format: "%.0f fps", lastFPS)
        tip = String(format: "Stream live (%.1f fps).", lastFPS)
      }
    }

    statusDot.layer?.backgroundColor = color.cgColor
    statusDot.toolTip = tip
    statusLabel.stringValue = text
    statusLabel.toolTip = tip
    statusLabel.textColor = color == .systemRed ? .systemRed : .secondaryLabelColor
  }

  private func perform(_ what: String, _ work: @escaping (PhoneLink) throws -> Void) {
    guard !isExternallyPaused() else { return }
    session.perform({ [weak self] link in
      guard self?.isExternallyPaused() == false else { return }
      try work(link)
    }) { [weak self] err in self?.showError("\(what): \(err)") }
  }

  private func wireInput() {
    mirrorView.onTouch = { [weak self] p, down in
      self?.perform("Touch") { try $0.touch(x: p.x, y: p.y, down: down) }
    }
    mirrorView.onLongPress = { [weak self] p in
      self?.perform("Long press") { try $0.gesture(x1: p.x, y1: p.y, x2: p.x, y2: p.y, duration: 0.8) }
    }
    mirrorView.onChord = { [weak self] chord in self?.perform("Key") { try $0.chord(chord) } }
    mirrorView.onText = { [weak self] text in self?.perform("Type") { try $0.paste(text) } }
    mirrorView.onPaste = { [weak self] in
      if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
        self?.perform("Paste") { try $0.paste(text) }
      } else {
        self?.perform("Paste") { try $0.chord([KeyMap.command, 0x19]) }
      }
    }
    mirrorView.onCopy = { [weak self] chord in
      self?.perform("Copy") { link in
        try link.chord(chord)
        Thread.sleep(forTimeInterval: 0.35)
        guard let text = try link.pasteboardText(), !text.isEmpty else { return }
        DispatchQueue.main.async {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(text, forType: .string)
        }
      }
    }
    mirrorView.onDropText = { [weak self] p, text in
      self?.perform("Drop") { link in
        try link.gesture(x1: p.x, y1: p.y, x2: p.x, y2: p.y, duration: 0.06)
        Thread.sleep(forTimeInterval: 0.4)
        try link.paste(text)
      }
    }
    mirrorView.onDropURL = { [weak self] url in self?.perform("Open link") { try $0.openURL(url) } }
    mirrorView.onClickWhilePaused = { [weak self] in self?.resume() }
  }

  @objc private func pressHome() { perform("Home") { try $0.home() } }

  @objc private func appSwitcher() {
    perform("App Switcher") { link in
      try link.home()
      Thread.sleep(forTimeInterval: 0.08)
      try link.home()
    }
  }

  @objc private func spotlight() {
    let screen = mirrorView.screenSize
    guard screen.height > 0 else { return }
    perform("Spotlight") { link in
      try link.home()
      Thread.sleep(forTimeInterval: 0.6)
      try link.gesture(x1: screen.width / 2, y1: screen.height * 0.35,
                       x2: screen.width / 2, y2: screen.height * 0.6, duration: 0.3)
    }
  }

  @objc private func pressLock() {
    guard !isExternallyPaused() else { return }
    // The video stream wakes the display, so stop reading frames until asked.
    pauseReason = .locked
    mirrorView.paused = true
    beginOp("Locking…")
    perform("Lock") { [weak self] link in
      try link.lock()
      self?.endOp()
    }
  }

  @objc private func togglePause() {
    if mirrorView.paused {
      resume()
    } else {
      pause(reason: .user)
    }
  }

  private func pause(reason: PauseReason) {
    pauseReason = reason
    mirrorView.paused = true
    session.reset()
    refreshStatusUI()
  }

  @objc private func takeOver() {
    beginOp("Taking over…")
    session.perform({ [weak self] link in
      try link.takeOver()
      DispatchQueue.main.async {
        self?.resume()
        self?.endOp()
      }
    }) { [weak self] err in self?.showError("Take Over: \(err)") }
  }

  @objc private func unlock() {
    guard !isExternallyPaused() else { return }
    resume()
    beginOp("Unlocking…")
    perform("Unlock") { [weak self] link in
      try link.unlock()
      self?.endOp()
    }
  }

  @objc private func hardResetTunnel() {
    guard !isResetting, !isExternallyPaused() else { return }
    isResetting = true
    mirrorView.paused = true
    beginOp("Resetting tunnel…")
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      defer { DispatchQueue.main.async { self?.isResetting = false } }
      self?.session.resetSync(timeout: 2)
      // Clear cached lightpinky port/layout files so the next tunnel rediscovers cleanly.
      let runDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/lightpinky/run")
      if let entries = try? FileManager.default.contentsOfDirectory(at: runDir, includingPropertiesForKeys: nil) {
        for url in entries where url.lastPathComponent.hasPrefix("layout-") || url.lastPathComponent.hasPrefix("ports-") {
          try? FileManager.default.removeItem(at: url)
        }
      }
      let proc = Process()
      let errPipe = Pipe()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      proc.arguments = [
        "-e",
        "do shell script \"/bin/launchctl kickstart -k system/com.apple.remoted; /usr/bin/killall CoreDeviceService 2>/dev/null || true\" with administrator privileges",
      ]
      proc.standardError = errPipe
      do {
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
          let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "canceled"
          self?.showError("Reset failed: \(msg)")
          DispatchQueue.main.async { self?.resume() }
          return
        }
      } catch {
        self?.showError("Reset failed: \(error.localizedDescription)")
        DispatchQueue.main.async { self?.resume() }
        return
      }
      Thread.sleep(forTimeInterval: 1.5)
      DispatchQueue.main.async {
        self?.lastFrameAt = 0
        self?.resume()
        self?.endOp()
      }
    }
  }

  private var aipPausePath: String {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("repo/ai/ascii-iphone-screenshot/.paused").path
  }

  private func isExternallyPaused() -> Bool {
    if PhonePause.isPaused() || FileManager.default.fileExists(atPath: aipPausePath) { return true }
    if ProcessInfo.processInfo.environment["PHONEMIRROR_STILL"] != nil { return false }
    let fd = open(PhonePause.defaultPath + ".owner", O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return true }
    defer { close(fd) }
    // The local recorder holds an exclusive lock only after checking ownership.
    return flock(fd, LOCK_SH | LOCK_NB) == 0 || errno != EWOULDBLOCK
  }

  private func resume() {
    guard !isExternallyPaused() else { return }
    pauseReason = nil
    errorBanner = nil
    lastFrameAt = 0
    mirrorView.paused = false
    refreshStatusUI()
  }

  // MARK: Stream

  private func startStreaming() {
    streamRunning = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      var frames = 0
      var windowStart = ProcessInfo.processInfo.systemUptime
      var fps = 0.0
      var lastStatus = 0.0
      var orientation = Orientation.rot0
      var locked = false

      while self.streamRunning {
        if self.isExternallyPaused() {
          Thread.sleep(forTimeInterval: 0.2)
          continue
        }
        if self.session.hasPendingInput || self.mirrorView.paused {
          Thread.sleep(forTimeInterval: 0.01)
          continue
        }
        autoreleasepool {
          do {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStatus >= 3 && !self.session.hasPendingInput {
              lastStatus = now
              if let status = try? self.session.read({ try $0.status() }) {
                orientation = Orientation(reported: status.orientation)
                locked = status.locked
              }
            }
            if let image = try self.session.read({ try $0.frame(wait: 0.03) }) {
              frames += 1
              let now = ProcessInfo.processInfo.systemUptime
              if now - windowStart >= 1 {
                fps = Double(frames) / (now - windowStart)
                frames = 0
                windowStart = now
              }
              let shownOrientation = orientation, shownLocked = locked, shownFPS = fps
              DispatchQueue.main.async {
                guard !self.mirrorView.paused && !self.isExternallyPaused() else { return }
                if self.mirrorView.update(frame: image, orientation: shownOrientation) { self.fitWindow() }
                self.locked = shownLocked
                self.lastFPS = shownFPS
                self.lastFrameAt = ProcessInfo.processInfo.systemUptime
                self.refreshStatusUI()
              }
            } else {
              Thread.sleep(forTimeInterval: 0.008)
            }
          } catch {
            let message = error.localizedDescription
            let busy = error is DisplayStreamError
              || message.contains("mediastream")
            self.session.reset()
            if busy {
              // Do not auto-takeover: wait for the user to pause the other Mac and click.
              self.mirrorView.paused = true
              DispatchQueue.main.async {
                self.pauseReason = .taken(message)
                self.errorBanner = nil
                self.refreshStatusUI()
              }
            } else {
              self.showError("Waiting: \(message)", hold: 4)
              Thread.sleep(forTimeInterval: 3)
            }
          }
        }
      }
    }
  }
}

private extension CGFloat {
  var nonZero: CGFloat? { self == 0 ? nil : self }
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
