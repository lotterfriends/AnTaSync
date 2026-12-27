import Cocoa
import FlutterMacOS

/// The icon in the menu bar, and what the system looks like. The Dart side is lib/desktop.dart and
/// lib/system_style.dart.
class Desktop: NSObject {
  private let window: NSWindow
  private let openWindow: () -> Void
  private let trayChannel: FlutterMethodChannel
  private let styleChannel: FlutterMethodChannel
  private let state = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private var statusItem: NSStatusItem?

  init(window: NSWindow, messenger: FlutterBinaryMessenger, openWindow: @escaping () -> Void) {
    self.window = window
    self.openWindow = openWindow
    trayChannel = FlutterMethodChannel(name: "antasync/desktop", binaryMessenger: messenger)
    styleChannel = FlutterMethodChannel(name: "antasync/style", binaryMessenger: messenger)
    super.init()
    trayChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "showWindow" {
        self?.openWindow()
        result(nil)
        return
      }
      guard let self = self, call.method == "setTray", let arguments = call.arguments as? [String: String] else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.setTray(icon: arguments["icon"] ?? "", text: arguments["text"] ?? "")
      result(true)
    }
    styleChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self, call.method == "read" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(self.readStyle(dark: call.arguments as? Bool ?? false))
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(colorsChanged), name: NSColor.systemColorsDidChangeNotification, object: nil)
  }

  // MARK: Menu bar

  private func setTray(icon: String, text: String) {
    let item = statusItem ?? makeStatusItem()
    statusItem = item
    let image = Bundle.main.privateFrameworksURL
      .map { $0.appendingPathComponent("App.framework/Resources/flutter_assets/assets/tray/\(icon).png") }
      .flatMap { NSImage(contentsOf: $0) }
    image?.size = NSSize(width: 18, height: 18)
    image?.accessibilityDescription = "AnTaSync: \(text)"
    item.button?.image = image
    item.button?.toolTip = "AnTaSync: \(text)"
    state.title = text
  }

  private func makeStatusItem() -> NSStatusItem {
    let menu = NSMenu()
    menu.autoenablesItems = false
    state.isEnabled = false
    menu.addItem(state)
    menu.addItem(.separator())
    add("Open AnTaSync", "open", to: menu)
    add("Open folder", "folder", to: menu)
    add("Sync now", "sync", to: menu)
    menu.addItem(.separator())
    add("Quit", "quit", to: menu)
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.menu = menu
    return item
  }

  private func add(_ title: String, _ action: String, to menu: NSMenu) {
    let item = NSMenuItem(title: title, action: #selector(menuItemChosen), keyEquivalent: "")
    item.target = self
    item.representedObject = action
    menu.addItem(item)
  }

  @objc private func menuItemChosen(_ item: NSMenuItem) {
    guard let action = item.representedObject as? String else { return }
    if action == "open" {
      openWindow()
    } else {
      trayChannel.invokeMethod("menu", arguments: action)
    }
  }

  // MARK: Style

  @objc private func colorsChanged() {
    styleChannel.invokeMethod("changed", arguments: nil)
  }

  private func readStyle(dark: Bool) -> [String: Any] {
    guard let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return [:] }
    // The title bar follows the setting of the app.
    window.appearance = appearance
    var result: [String: Any] = ["fontSize": Double(NSFont.systemFontSize)]
    appearance.performAsCurrentDrawingAppearance {
      result["window"] = argb(.windowBackgroundColor)
      result["content"] = argb(.textBackgroundColor)
      result["accent"] = argb(.controlAccentColor)
    }
    return result.compactMapValues { $0 }
  }

  private func argb(_ color: NSColor) -> Int64? {
    guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
    func part(_ value: CGFloat) -> Int64 { Int64((min(max(value, 0), 1) * 255).rounded()) }
    return 0xFF00_0000 | part(rgb.redComponent) << 16 | part(rgb.greenComponent) << 8 | part(rgb.blueComponent)
  }
}
