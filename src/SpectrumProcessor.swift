import Accelerate
import Foundation

enum SpectrumFFTSize: Int, CaseIterable, Identifiable {
  case small = 2_048
  case medium = 4_096
  case large = 8_192

  var id: Int { rawValue }
  var title: String { "\(rawValue)" }
}

enum SpectrumAggregation: String, CaseIterable, Identifiable {
  case peak
  case rms
  case averagePower

  var id: String { rawValue }
  var title: String {
    switch self {
    case .peak: "ピーク"
    case .rms: "RMS"
    case .averagePower: "平均パワー"
    }
  }
}

enum SpectrumMotionStyle: String, CaseIterable, Identifiable {
  case smooth
  case dynamic

  var id: String { rawValue }
  var title: String { self == .smooth ? "なめらか" : "ダイナミック（旧版風）" }
}

/// Converts a window of audio into smoothed, logarithmically spaced levels.
/// Its FFT workspaces are allocated only when the selected size changes.
final class SpectrumProcessor {
  let bandCount: Int
  private(set) var sampleRate: Double
  private(set) var fftSize: SpectrumFFTSize
  private(set) var aggregation: SpectrumAggregation
  private(set) var motionStyle: SpectrumMotionStyle
  private(set) var minimumFrequencyHz: Double
  private(set) var maximumFrequencyHz: Double

  private var fftSetup: FFTSetup?
  private var window: [Float] = []
  private var windowedSamples: [Float] = []
  private var realParts: [Float] = []
  private var imaginaryParts: [Float] = []
  private var powers: [Float] = []
  private var binRanges: [(start: Int, end: Int)] = []
  private var smoothed: [Float]

  init(
    sampleRate: Double,
    fftSize: SpectrumFFTSize,
    aggregation: SpectrumAggregation,
    motionStyle: SpectrumMotionStyle,
    minimumFrequencyHz: Double,
    maximumFrequencyHz: Double,
    bandCount: Int = 32
  ) {
    self.sampleRate = sampleRate
    self.fftSize = fftSize
    self.aggregation = aggregation
    self.motionStyle = motionStyle
    self.minimumFrequencyHz = minimumFrequencyHz
    self.maximumFrequencyHz = maximumFrequencyHz
    self.bandCount = bandCount
    smoothed = Array(repeating: 0, count: bandCount)
    configureWorkspaces()
    calculateBinRanges()
  }

  deinit {
    if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
  }

  func configure(
    sampleRate: Double,
    fftSize: SpectrumFFTSize,
    aggregation: SpectrumAggregation,
    motionStyle: SpectrumMotionStyle,
    minimumFrequencyHz: Double,
    maximumFrequencyHz: Double
  ) {
    let sizeChanged = self.fftSize != fftSize
    let rangeChanged = self.sampleRate != sampleRate
      || self.minimumFrequencyHz != minimumFrequencyHz
      || self.maximumFrequencyHz != maximumFrequencyHz

    self.sampleRate = sampleRate
    self.fftSize = fftSize
    self.aggregation = aggregation
    self.motionStyle = motionStyle
    self.minimumFrequencyHz = minimumFrequencyHz
    self.maximumFrequencyHz = maximumFrequencyHz

    if sizeChanged {
      if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
      configureWorkspaces()
      smoothed = Array(repeating: 0, count: bandCount)
    }
    if sizeChanged || rangeChanged { calculateBinRanges() }
  }

  func process(_ input: [Float]) -> [CGFloat] {
    guard input.count >= fftSize.rawValue else { return decay() }
    let n = fftSize.rawValue
    var rms: Float = 0
    input.withUnsafeBufferPointer {
      vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(n))
    }

    guard rms >= 0.0006 else { return decay() }
    guard let fftSetup else { return decay() }

    input.withUnsafeBufferPointer { source in
      windowedSamples.withUnsafeMutableBufferPointer { windowed in
        realParts.withUnsafeMutableBufferPointer { real in
          imaginaryParts.withUnsafeMutableBufferPointer { imaginary in
            powers.withUnsafeMutableBufferPointer { power in
              vDSP_vmul(
                source.baseAddress!, 1, window, 1, windowed.baseAddress!, 1, vDSP_Length(n))
              var split = DSPSplitComplex(
                realp: real.baseAddress!, imagp: imaginary.baseAddress!)
              windowed.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
              }
              vDSP_fft_zrip(
                fftSetup, &split, 1, vDSP_Length(log2(Float(n))), FFTDirection(FFT_FORWARD))
              vDSP_zvmags(&split, 1, power.baseAddress!, 1, vDSP_Length(n / 2))
            }
          }
        }
      }
    }

    for band in 0..<bandCount {
      let range = binRanges[band]
      guard range.start < range.end else {
        smoothed[band] *= 0.78
        continue
      }
      var peakPower: Float = 0
      var powerSum: Float = 0
      for bin in range.start..<range.end {
        let power = powers[bin]
        peakPower = max(peakPower, power)
        powerSum += power
      }

      let binCount = Float(range.end - range.start)
      let bandPower = powerSum / binCount
      let normalized: Float
      let curve: Float
      let isDynamic = motionStyle == .dynamic
      let referenceAmplitude: Float = isDynamic ? 0.34 : 0.5
      let responseCurve: Float = isDynamic ? 0.48 : 0.65
      switch aggregation {
      case .peak:
        let amplitude = sqrt(max(0, peakPower)) * (4.0 / Float(n))
        normalized = amplitude / referenceAmplitude
        curve = responseCurve
      case .rms:
        let amplitude = sqrt(max(0, bandPower)) * (4.0 / Float(n))
        normalized = amplitude / referenceAmplitude
        curve = responseCurve
      case .averagePower:
        let meanPower = max(0, bandPower) * (16.0 / Float(n * n))
        normalized = meanPower / (referenceAmplitude * referenceAmplitude)
        curve = responseCurve
      }
      let target = pow(min(1, normalized), curve)
      let attack: Float = isDynamic ? 0.82 : 0.55
      let release: Float = isDynamic ? 0.42 : 0.22
      smoothed[band] = target > smoothed[band]
        ? smoothed[band] * (1 - attack) + target * attack
        : smoothed[band] * (1 - release) + target * release
    }
    return snapshot()
  }

  func decay() -> [CGFloat] {
    for index in smoothed.indices { smoothed[index] *= 0.86 }
    return snapshot()
  }

  private func configureWorkspaces() {
    let n = fftSize.rawValue
    fftSetup = vDSP_create_fftsetup(vDSP_Length(log2(Float(n))), FFTRadix(kFFTRadix2))
    window = Array(repeating: 0, count: n)
    vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
    windowedSamples = Array(repeating: 0, count: n)
    realParts = Array(repeating: 0, count: n / 2)
    imaginaryParts = Array(repeating: 0, count: n / 2)
    powers = Array(repeating: 0, count: n / 2)
  }

  private func calculateBinRanges() {
    let binWidth = sampleRate / Double(fftSize.rawValue)
    let nyquist = sampleRate / 2
    let upper = min(maximumFrequencyHz, nyquist)
    let lower = min(minimumFrequencyHz, upper * 0.95)
    binRanges = (0..<bandCount).map { band in
      let startHz = lower * pow(upper / max(1, lower), Double(band) / Double(bandCount))
      let endHz = lower * pow(upper / max(1, lower), Double(band + 1) / Double(bandCount))
      let startBin = max(1, Int(floor(startHz / binWidth)))
      let endBin = min(
        fftSize.rawValue / 2,
        max(startBin + 1, Int(ceil(endHz / binWidth))))
      return (startBin, endBin)
    }
  }

  private func snapshot() -> [CGFloat] {
    smoothed.map { CGFloat(max(0.015, $0)) }
  }
}
