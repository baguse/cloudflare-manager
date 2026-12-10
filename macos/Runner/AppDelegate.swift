import Cocoa
import FlutterMacOS

private let headlessCliCommands: Set<String> = [
  "daemon", "status", "start", "stop", "restart",
  "api-key", "install-service", "uninstall-service",
  "tunnel", "service", "--version", "-v", "help", "--help"
]

func isHeadlessCliInvocation() -> Bool {
  let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
  if args.contains("--hidden") { return false }
  guard let first = args.first else { return false }
  return headlessCliCommands.contains(first)
}

func isHiddenLaunch() -> Bool {
  return CommandLine.arguments.contains("--hidden")
}

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    if isHeadlessCliInvocation() {
      NSApp.setActivationPolicy(.prohibited)
    }
    super.applicationWillFinishLaunching(notification)
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    if isHeadlessCliInvocation() || isHiddenLaunch() {
      mainFlutterWindow?.orderOut(nil)
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
