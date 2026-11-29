import AppKit
import Combine
import SwiftUI

struct SpectrumBarsPreview: NSViewRepresentable {
  let model: SpectrumModel

  func makeNSView(context: Context) -> SpectrumBarsView {
    SpectrumBarsView(model: model, touchBar: false)
  }

  func updateNSView(_ nsView: SpectrumBarsView, context: Context) {}
}

/// Shared renderer for the app window preview and Touch Bar surface.
final class SpectrumBarsView: NSView {
  private let model: SpectrumModel
  private let isTouchBar: Bool
  private var levelsToken: AnyCancellable?
  private var modeToken: AnyCancellable?
  private var levels = Array(repeating: CGFloat(0.015), count: 32)
  private var mode: SpectrumDisplayMode

  init(model: SpectrumModel, touchBar: Bool) {
    self.model = model
    isTouchBar = touchBar
    mode = model.displayMode
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = touchBar ? NSColor.clear.cgColor : NSColor.windowBackgroundColor.cgColor
    levelsToken = model.$levels.receive(on: RunLoop.main).sink { [weak self] in
      self?.levels = $0
      self?.needsDisplay = true
    }
    modeToken = model.$displayMode.receive(on: RunLoop.main).sink { [weak self] in
      self?.mode = $0
      self?.needsDisplay = true
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isOpaque: Bool { !isTouchBar }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if !isTouchBar {
      NSColor.windowBackgroundColor.setFill()
      bounds.fill()
    }

    let count = max(1, levels.count)
    let usableHeight = max(1, bounds.height - 8)
    if mode == .bars {
      let barWidth = bounds.width / CGFloat(count)
      for (index, level) in levels.enumerated() {
        let height = max(isTouchBar ? 1.2 : 1.5, usableHeight * min(1, level))
        let rect = NSRect(
          x: CGFloat(index) * barWidth, y: 4, width: barWidth + 0.5, height: height)
        color(for: index, count: count).setFill()
        NSBezierPath(rect: rect).fill()
      }
    } else if count > 1 {
      for index in 0..<(count - 1) {
        let first = NSPoint(
          x: CGFloat(index) / CGFloat(count - 1) * bounds.width,
          y: 4 + usableHeight * min(1, levels[index]))
        let second = NSPoint(
          x: CGFloat(index + 1) / CGFloat(count - 1) * bounds.width,
          y: 4 + usableHeight * min(1, levels[index + 1]))
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.move(to: first)
        path.line(to: second)
        color(for: index, count: count).setStroke()
        path.stroke()
      }
    }
  }

  private func color(for index: Int, count: Int) -> NSColor {
    NSColor(
      calibratedHue: CGFloat(index) / CGFloat(count), saturation: 0.9, brightness: 0.98, alpha: 1)
  }
}
