import SwiftUI

struct ContentView: View {
  @ObservedObject var model: SpectrumModel

  var body: some View {
    VStack(spacing: 16) {
      Text("SpectrumBar").font(.title2.bold())
      SpectrumBarsPreview(model: model).frame(height: 128)
      Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)

      HStack(spacing: 12) {
        Picker("表示", selection: $model.displayMode) {
          ForEach(SpectrumDisplayMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .frame(width: 140)
        Button("音声解析を開始") { model.start() }
        Button("停止") { model.stop() }
        Toggle("Touch Bar表示", isOn: $model.touchBarEnabled)
          .toggleStyle(.switch)
      }

      HStack(spacing: 12) {
        Picker("FFTサイズ", selection: $model.fftSize) {
          ForEach(SpectrumFFTSize.allCases) { size in
            Text(size.title).tag(size)
          }
        }
        .frame(width: 130)
        Picker(
          "バンド集計",
          selection: Binding(
            get: { model.effectiveAggregation },
            set: { model.aggregation = $0 }))
        {
          ForEach(SpectrumAggregation.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .frame(width: 140)
        .disabled(model.motionStyle == .dynamic)
        Picker("反応", selection: $model.motionStyle) {
          ForEach(SpectrumMotionStyle.allCases) { style in
            Text(style.title).tag(style)
          }
        }
        .frame(width: 190)
      }
      if model.motionStyle == .dynamic {
        Text("旧版風ではピーク集計を使います")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      HStack(spacing: 18) {
        Stepper(
          "下限 \(Int(model.minimumFrequencyHz)) Hz",
          value: $model.minimumFrequencyHz,
          in: 20...500,
          step: 10
        )
        Stepper(
          "上限 \(Int(model.maximumFrequencyHz)) Hz",
          value: $model.maximumFrequencyHz,
          in: 1_000...20_000,
          step: 1_000
        )
      }
      .font(.callout)

      Text(
        "分解能: \(model.frequencyResolutionHz, specifier: "%.1f") Hz  •  上限: \(Int(model.effectiveMaximumFrequencyHz)) Hz"
      )
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(24)
    .frame(minWidth: 600, minHeight: 400)
  }
}
