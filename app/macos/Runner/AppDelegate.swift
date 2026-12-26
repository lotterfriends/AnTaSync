import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  private var desktop: Desktop?
  private var activity: NSObjectProtocol?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // No call to super, which does not implement this.
    // Otherwise macOS slows the app down as soon as no window is visible.
    activity = ProcessInfo.processInfo.beginActivity(
      options: .userInitiatedAllowingIdleSystemSleep, reason: "Syncing files")
    guard let window = mainFlutterWindow, let controller = window.contentViewController as? FlutterViewController
    else { return }
    window.delegate = self
    desktop = Desktop(window: window, messenger: controller.engine.binaryMessenger) { [weak self] in
      self?.showWindow()
    }
    // Usually the window starts it, but there may be none.
    controller.engine.run(withEntrypoint: nil)
    if CommandLine.arguments.contains("--background") {
      NSApp.setActivationPolicy(.accessory)
    } else {
      showWindow()
    }
  }

  private func showWindow() {
    NSApp.setActivationPolicy(.regular)
    mainFlutterWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  // Syncing goes on without the window. The app then only shows in the menu bar.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    sender.orderOut(nil)
    NSApp.setActivationPolicy(.accessory)
    return false
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showWindow()
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
