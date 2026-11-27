import AppKit
import Combine
import SwiftUI

struct ContentView: View {
  @ObservedObject var model: SpectrumModel
  var body: some View {
    VStack(spacing: 18) {
      Text("SpectrumBar").font(.title2.bold())
      SpectrumBarsPreview(model: model).frame(height: 128)
      Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
      HStack {
        Picker("スペクトラム表示", selection: $model.displayMode) {
          ForEach(SpectrumDisplayMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .frame(width: 150)
        Button("音声解析を開始") { model.start() }
        Button("停止") { model.stop() }
        Toggle(
          "Touch Bar表示",
          isOn: Binding(get: { model.touchBarEnabled }, set: { model.touchBarEnabled = $0 })
        )
        .toggleStyle(.switch)
      }
    }.padding(24).frame(minWidth: 520, minHeight: 260)
  }
}

struct SpectrumBarsPreview: NSViewRepresentable {
  let model: SpectrumModel
  func makeNSView(context: Context) -> SpectrumBarsView {
    SpectrumBarsView(model: model, touchBar: false)
  }
  func updateNSView(_ nsView: SpectrumBarsView, context: Context) {}
}

final class SpectrumBarsView: NSView {
  private let model: SpectrumModel
  private let isTouchBar: Bool
  private var levelsToken: AnyCancellable?
  private var modeToken: AnyCancellable?
  private var levels = Array(repeating: CGFloat(0.02), count: 32)
  private var mode: SpectrumDisplayMode
  init(model: SpectrumModel, touchBar: Bool) {
    self.model = model
    self.isTouchBar = touchBar
    self.mode = model.displayMode
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor =
      touchBar ? NSColor.clear.cgColor : NSColor.windowBackgroundColor.cgColor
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
        let rect = NSRect(x: CGFloat(index) * barWidth, y: 4, width: barWidth + 0.5, height: height)
        color(for: index, count: count).setFill()
        NSBezierPath(rect: rect).fill()
      }
    } else if count > 1 {
      let lineWidth: CGFloat = 1.5
      for index in 0..<(count - 1) {
        let first = NSPoint(
          x: CGFloat(index) / CGFloat(count - 1) * bounds.width,
          y: 4 + usableHeight * min(1, levels[index]))
        let second = NSPoint(
          x: CGFloat(index + 1) / CGFloat(count - 1) * bounds.width,
          y: 4 + usableHeight * min(1, levels[index + 1]))
        let path = NSBezierPath()
        path.lineWidth = lineWidth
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
