import Combine
import Foundation

enum SpectrumDisplayMode: String, CaseIterable, Identifiable {
  case bars
  case line
  var id: String { rawValue }
  var title: String { self == .bars ? "バー" : "線" }
}

/// Connects the audio source to the processor and publishes small display snapshots.
final class SpectrumModel: NSObject, ObservableObject {
  private let bandCount = 32
  private let sampleBuffer = AudioSampleRingBuffer()
  private let captureQueue = DispatchQueue(label: "SpectrumBar.audio", qos: .userInitiated)
  private let analysisQueue = DispatchQueue(label: "SpectrumBar.analysis", qos: .utility)

  @Published private(set) var levels = Array(repeating: CGFloat(0.015), count: 32)
  @Published private(set) var status = "停止中"
  @Published private(set) var sampleRate = 0.0
  @Published var touchBarEnabled = true
  @Published var displayMode: SpectrumDisplayMode = .bars
  @Published var fftSize: SpectrumFFTSize = .medium { didSet { updateProcessorSettings() } }
  @Published var aggregation: SpectrumAggregation = .rms {
    didSet { updateProcessorSettings() }
  }
  @Published var motionStyle: SpectrumMotionStyle = .smooth {
    didSet { updateProcessorSettings() }
  }
  @Published var minimumFrequencyHz = 30.0 { didSet { updateProcessorSettings() } }
  @Published var maximumFrequencyHz = 16_000.0 { didSet { updateProcessorSettings() } }

  private var capture: (any AudioCaptureSource)?
  private var processor: SpectrumProcessor?
  private var analysisSamples = Array(repeating: Float(0), count: SpectrumFFTSize.medium.rawValue)
  private var analysisTimer: DispatchSourceTimer?
  // Advanced on the main thread; async capture and analysis work carry a snapshot.
  private var session = 0

  var effectiveMaximumFrequencyHz: Double {
    guard sampleRate > 0 else { return maximumFrequencyHz }
    return min(maximumFrequencyHz, sampleRate / 2)
  }

  var frequencyResolutionHz: Double {
    guard sampleRate > 0 else { return 0 }
    return sampleRate / Double(fftSize.rawValue)
  }

  var effectiveAggregation: SpectrumAggregation {
    motionStyle == .dynamic ? .peak : aggregation
  }

  func start() {
    guard capture == nil else { return }
    session += 1
    let currentSession = session
    sampleBuffer.reset()
    status = "システム音声の許可を待っています…"

    let tap = SystemAudioTap(sampleBuffer: sampleBuffer)
    capture = tap
    captureQueue.async { [weak self, weak tap] in
      guard let self, let tap else { return }
      do {
        let rate = try tap.start()
        DispatchQueue.main.async {
          guard self.session == currentSession, self.capture === tap else { return }
          self.sampleRate = rate
          self.status = "音声を解析中（\(Int(rate.rounded())) Hz）"
          self.startAnalysis(sampleRate: rate, session: currentSession)
        }
      } catch {
        tap.stop()
        DispatchQueue.main.async {
          guard self.session == currentSession, self.capture === tap else { return }
          self.capture = nil
          self.status = "取得できません: \(error.localizedDescription)"
        }
      }
    }
  }

  func stop() {
    session += 1
    let tap = capture
    capture = nil
    captureQueue.sync { tap?.stop() }
    analysisQueue.sync {
      analysisTimer?.setEventHandler {}
      analysisTimer?.cancel()
      analysisTimer = nil
      processor = nil
      analysisSamples = Array(repeating: 0, count: fftSize.rawValue)
      sampleBuffer.reset()
    }
    sampleRate = 0
    status = "停止中"
    levels = Array(repeating: 0.015, count: bandCount)
  }

  private func startAnalysis(sampleRate: Double, session currentSession: Int) {
    let size = fftSize
    let aggregation = effectiveAggregation
    let motionStyle = motionStyle
    let minimumFrequency = minimumFrequencyHz
    let maximumFrequency = maximumFrequencyHz
    analysisQueue.async { [weak self] in
      guard let self else { return }
      self.processor = SpectrumProcessor(
        sampleRate: sampleRate,
        fftSize: size,
        aggregation: aggregation,
        motionStyle: motionStyle,
        minimumFrequencyHz: minimumFrequency,
        maximumFrequencyHz: maximumFrequency,
        bandCount: self.bandCount
      )
      self.analysisSamples = Array(repeating: 0, count: size.rawValue)

      let timer = DispatchSource.makeTimerSource(queue: self.analysisQueue)
      timer.schedule(
        deadline: .now(), repeating: .nanoseconds(66_666_667), leeway: .milliseconds(4))
      timer.setEventHandler { [weak self] in self?.analyzeNextFrame(session: currentSession) }
      self.analysisTimer = timer
      timer.resume()
    }
  }

  private func analyzeNextFrame(session currentSession: Int) {
    guard let processor else { return }
    let nextLevels: [CGFloat]
    if sampleBuffer.copyLatest(into: &analysisSamples) {
      nextLevels = processor.process(analysisSamples)
    } else {
      nextLevels = processor.decay()
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.session == currentSession else { return }
      self.levels = nextLevels
    }
  }

  private func updateProcessorSettings() {
    let size = fftSize
    let aggregation = effectiveAggregation
    let motionStyle = motionStyle
    let minimumFrequency = minimumFrequencyHz
    let maximumFrequency = maximumFrequencyHz
    analysisQueue.async { [weak self] in
      guard let self, let processor = self.processor else { return }
      processor.configure(
        sampleRate: processor.sampleRate,
        fftSize: size,
        aggregation: aggregation,
        motionStyle: motionStyle,
        minimumFrequencyHz: minimumFrequency,
        maximumFrequencyHz: maximumFrequency
      )
      if self.analysisSamples.count != size.rawValue {
        self.analysisSamples = Array(repeating: 0, count: size.rawValue)
      }
    }
  }
}
