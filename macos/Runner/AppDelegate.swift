import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  private var macOsChannel: FlutterMethodChannel?
  private var statusItem: NSStatusItem?

  private var statusMenuItem: NSMenuItem?
  private var trafficMenuItem: NSMenuItem?
  private var toggleMenuItem: NSMenuItem?
  private var reconnectMenuItem: NSMenuItem?

  private var currentStatus: String = "disconnected"
  private var currentRoutingMode: String = "smart_ru_direct"
  private var currentDesktopMode: String = "tun"
  private var currentDownSpeed: Int64 = 0
  private var currentUpSpeed: Int64 = 0
  private var currentTotalBytes: Int64 = 0

  private var isTunnelActive: Bool {
    return currentStatus == "connected" ||
      currentStatus == "connecting" ||
      currentStatus == "disconnecting"
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)

    mainFlutterWindow?.delegate = self
    setupStatusBar()

    if let controller = mainFlutterWindow?.contentViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "net.linkpc.client/macos",
        binaryMessenger: controller.engine.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(nil)
          return
        }
        switch call.method {
        case "updateTrayState":
          if let args = call.arguments as? [String: Any] {
            self.currentStatus = args["status"] as? String ?? self.currentStatus
            self.currentRoutingMode = args["routingMode"] as? String ?? self.currentRoutingMode
            self.currentDesktopMode = args["desktopMode"] as? String ?? self.currentDesktopMode
            self.currentDownSpeed = (args["downSpeed"] as? NSNumber)?.int64Value ?? 0
            self.currentUpSpeed = (args["upSpeed"] as? NSNumber)?.int64Value ?? 0
            self.currentTotalBytes = (args["totalBytes"] as? NSNumber)?.int64Value ?? 0
            self.refreshStatusBar()
          }
          result(nil)
        case "showWindow":
          self.showMainWindow()
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      macOsChannel = channel
    }

    refreshStatusBar()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return !isTunnelActive
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      showMainWindow()
    }
    return true
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if isTunnelActive {
      sender.orderOut(nil)
      return false
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func applicationWillTerminate(_ notification: Notification) {
    // Terminate any privileged TUN helper or bundled sing-box process cleanly
    let privTask = Process()
    privTask.launchPath = "/usr/bin/sudo"
    privTask.arguments = ["-n", "/usr/bin/pkill", "-f", "linkpc-sing-box"]
    try? privTask.run()
    privTask.waitUntilExit()

    let bundledSingBox = (Bundle.main.bundlePath as NSString)
      .appendingPathComponent("Contents/MacOS/sing-box")
    let userTask = Process()
    userTask.launchPath = "/usr/bin/pkill"
    userTask.arguments = ["-f", bundledSingBox]
    try? userTask.run()
    userTask.waitUntilExit()
  }

  private func setupStatusBar() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()

    let statusEntry = NSMenuItem(title: "linkpc • Отключено", action: nil, keyEquivalent: "")
    statusEntry.isEnabled = false
    menu.addItem(statusEntry)
    statusMenuItem = statusEntry

    let trafficEntry = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    trafficEntry.isEnabled = false
    trafficEntry.isHidden = true
    menu.addItem(trafficEntry)
    trafficMenuItem = trafficEntry

    menu.addItem(NSMenuItem.separator())

    let toggleEntry = NSMenuItem(title: "Подключить", action: #selector(onToggleClicked), keyEquivalent: "")
    toggleEntry.target = self
    menu.addItem(toggleEntry)
    toggleMenuItem = toggleEntry

    let reconnectEntry = NSMenuItem(title: "Переподключить", action: #selector(onReconnectClicked), keyEquivalent: "")
    reconnectEntry.target = self
    reconnectEntry.isHidden = true
    menu.addItem(reconnectEntry)
    reconnectMenuItem = reconnectEntry

    menu.addItem(NSMenuItem.separator())

    let openEntry = NSMenuItem(title: "Открыть linkpc", action: #selector(onOpenWindowClicked), keyEquivalent: "")
    openEntry.target = self
    menu.addItem(openEntry)

    let quitEntry = NSMenuItem(title: "Выход", action: #selector(onQuitClicked), keyEquivalent: "q")
    quitEntry.target = self
    menu.addItem(quitEntry)

    item.menu = menu
    statusItem = item
  }

  private func refreshStatusBar() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }

      let symbolName: String
      let statusLabel: String
      switch self.currentStatus {
      case "connected":
        symbolName = "checkmark.shield.fill"
        let modeText = self.currentDesktopMode == "tun" ? "TUN" : "Прокси"
        let routeText = self.currentRoutingMode == "smart_ru_direct" ? "Умный" : "Полный"
        statusLabel = "linkpc • Активен (\(modeText) · \(routeText))"
      case "connecting":
        symbolName = "shield.lefthalf.filled"
        statusLabel = "linkpc • Подключение..."
      case "disconnecting":
        symbolName = "shield.lefthalf.filled"
        statusLabel = "linkpc • Отключение..."
      case "error":
        symbolName = "exclamationmark.shield.fill"
        statusLabel = "linkpc • Ошибка шлюза"
      default:
        symbolName = "shield"
        statusLabel = "linkpc • Отключено"
      }

      if let button = self.statusItem?.button {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "linkpc")
          ?? NSImage(systemSymbolName: "shield", accessibilityDescription: "linkpc")
        image?.isTemplate = true
        button.image = image
        button.toolTip = statusLabel
      }

      self.statusMenuItem?.title = statusLabel

      if self.currentStatus == "connected" {
        let downStr = self.formatSpeed(self.currentDownSpeed)
        let upStr = self.formatSpeed(self.currentUpSpeed)
        let totalStr = self.formatBytes(self.currentTotalBytes)
        self.trafficMenuItem?.title = "↓ \(downStr)  ↑ \(upStr) • \(totalStr)"
        self.trafficMenuItem?.isHidden = false
      } else {
        self.trafficMenuItem?.isHidden = true
      }

      switch self.currentStatus {
      case "connected":
        self.toggleMenuItem?.title = "Отключить"
        self.toggleMenuItem?.isEnabled = true
        self.reconnectMenuItem?.isHidden = false
        self.reconnectMenuItem?.isEnabled = true
      case "connecting", "disconnecting":
        self.toggleMenuItem?.title = "Ожидание..."
        self.toggleMenuItem?.isEnabled = false
        self.reconnectMenuItem?.isHidden = true
      default:
        self.toggleMenuItem?.title = "Подключить"
        self.toggleMenuItem?.isEnabled = true
        self.reconnectMenuItem?.isHidden = true
      }
    }
  }

  private func showMainWindow() {
    DispatchQueue.main.async { [weak self] in
      guard let window = self?.mainFlutterWindow else { return }
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  @objc private func onToggleClicked() {
    let action = isTunnelActive ? "disconnect" : "connect"
    macOsChannel?.invokeMethod("trayAction", arguments: action)
  }

  @objc private func onReconnectClicked() {
    macOsChannel?.invokeMethod("trayAction", arguments: "reconnect")
  }

  @objc private func onOpenWindowClicked() {
    showMainWindow()
  }

  @objc private func onQuitClicked() {
    if macOsChannel != nil {
      macOsChannel?.invokeMethod("trayAction", arguments: "quit")
    } else {
      NSApp.terminate(nil)
    }
  }

  private func formatSpeed(_ bytesPerSec: Int64) -> String {
    if bytesPerSec <= 0 { return "0.0 Кбит/с" }
    let bitsPerSec = Double(bytesPerSec) * 8.0
    if bitsPerSec < 1_000_000.0 {
      return String(format: "%.1f Кбит/с", bitsPerSec / 1_000.0)
    } else if bitsPerSec < 1_000_000_000.0 {
      return String(format: "%.1f Мбит/с", bitsPerSec / 1_000_000.0)
    } else {
      return String(format: "%.1f Гбит/с", bitsPerSec / 1_000_000_000.0)
    }
  }

  private func formatBytes(_ bytes: Int64) -> String {
    if bytes <= 0 { return "0 B" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var idx = 0
    while value >= 1024.0 && idx < units.count - 1 {
      value /= 1024.0
      idx += 1
    }
    if idx == 0 {
      return "\(bytes) B"
    }
    return String(format: "%.1f %@", value, units[idx])
  }
}
