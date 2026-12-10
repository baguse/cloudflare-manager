import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()

    if isHeadlessCliInvocation() || isHiddenLaunch() {
      self.isReleasedWhenClosed = false
      self.orderOut(nil)
    } else {
      self.setFrame(windowFrame, display: true)
    }
  }
}
