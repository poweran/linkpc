import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let currentFrame = self.frame
    let targetWidth = max(540.0, min(currentFrame.size.width, 620.0))
    let targetHeight = max(760.0, currentFrame.size.height)
    let adjustedFrame = NSRect(
      x: currentFrame.origin.x,
      y: currentFrame.origin.y - (targetHeight - currentFrame.size.height) * 0.5,
      width: targetWidth,
      height: targetHeight
    )

    self.contentViewController = flutterViewController
    self.setFrame(adjustedFrame, display: true)
    self.minSize = NSSize(width: 420.0, height: 620.0)
    self.title = "linkpc"
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
