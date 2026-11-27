import Accelerate
import AudioToolbox
import Combine
import CoreAudio
import Foundation

enum SpectrumDisplayMode: String, CaseIterable, Identifiable {
  case bars
  case line
  var id: String { rawValue }
  var title: String { self == .bars ? "バー" : "線" }
}

final class SpectrumModel: NSObject, ObservableObject {
  private let bandCount = 32
  @Published private(set) var levels = Array(repeating: CGFloat(0.02), count: 32)
  @Published private(set) var status = "停止中"
  @Published var touchBarEnabled = true
  @Published var displayMode: SpectrumDisplayMode = .bars

  private let captureQueue = DispatchQueue(label: "SpectrumBar.audio", qos: .userInitiated)
  private let analysisQueue = DispatchQueue(label: "SpectrumBar.analysis", qos: .utility)
  private var capture: SystemAudioTap?
  private var stopped = true
  private var pendingSamples: [Float] = []
  private var smoothed = [Float](repeating: 0, count: 32)
  private var lastAnalysis = CFAbsoluteTimeGetCurrent()
  private var lastPublish = CFAbsoluteTimeGetCurrent()
  private let fftSize = 2048
  private lazy var fftSetup = vDSP_create_fftsetup(
    vDSP_Length(log2(Float(fftSize))), FFTRadix(kFFTRadix2))
  private lazy var hannWindow: [Float] = {
    var window = [Float](repeating: 0, count: fftSize)
    vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
    return window
  }()
  deinit { if let fftSetup { vDSP_destroy_fftsetup(fftSetup) } }

  func start() {
    guard capture == nil else { return }
    analysisQueue.sync {
      stopped = false
      pendingSamples.removeAll(keepingCapacity: false)
      smoothed = Array(repeating: 0, count: bandCount)
      lastAnalysis = CFAbsoluteTimeGetCurrent()
    }
    status = "システム音声の許可を待っています…"
    let tap = SystemAudioTap { [weak self] samples in
      self?.analysisQueue.async { [weak self] in self?.consume(samples) }
    }
    capture = tap
    captureQueue.async { [weak self, weak tap] in
      guard let self, let tap else { return }
      do {
        try tap.start()
        DispatchQueue.main.async { if !self.stopped { self.status = "音声を解析中" } }
      } catch {
        tap.stop()
        DispatchQueue.main.async {
          self.capture = nil
          self.status = "取得できません: \(error.localizedDescription)"
        }
      }
    }
  }

  func stop() {
    let tap = capture
    capture = nil
    captureQueue.sync { tap?.stop() }
    analysisQueue.sync {
      stopped = true
      pendingSamples.removeAll(keepingCapacity: false)
      smoothed = Array(repeating: 0, count: bandCount)
    }
    status = "停止中"
    levels = Array(repeating: 0.02, count: bandCount)
  }

  private func consume(_ mono: [Float]) {
    guard !stopped, !mono.isEmpty else { return }
    let frames = mono.count
    // Quiet frames only decay the display; skip their FFT.
    var rms: Float = 0
    vDSP_rmsqv(mono, 1, &rms, vDSP_Length(frames))
    if rms < 0.0006 {
      pendingSamples.removeAll(keepingCapacity: true)
      for index in smoothed.indices { smoothed[index] *= 0.86 }
      publishIfDue()
      return
    }

    pendingSamples.append(contentsOf: mono)
    guard pendingSamples.count >= fftSize else { return }
    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastAnalysis >= 1.0 / 15.0 else { return }
    lastAnalysis = now
    analyze(Array(pendingSamples.suffix(fftSize)))
    pendingSamples = Array(pendingSamples.suffix(fftSize / 2))
  }

  private func analyze(_ samples: [Float]) {
    let n = fftSize
    guard let setup = fftSetup else { return }
    var input = samples
    vDSP_vmul(input, 1, hannWindow, 1, &input, 1, vDSP_Length(n))
    var real = [Float](repeating: 0, count: n / 2)
    var imag = [Float](repeating: 0, count: n / 2)
    let magnitudes: [Float] = input.withUnsafeBufferPointer { source in
      real.withUnsafeMutableBufferPointer { realBuffer in
        imag.withUnsafeMutableBufferPointer { imagBuffer in
          var split = DSPSplitComplex(
            realp: realBuffer.baseAddress!, imagp: imagBuffer.baseAddress!)
          source.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
          }
          vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Float(n))), FFTDirection(FFT_FORWARD))
          var result = [Float](repeating: 0, count: n / 2)
          vDSP_zvmags(&split, 1, &result, 1, vDSP_Length(n / 2))
          return result
        }
      }
    }
    let firstLogBin = log(2.0)
    let logBinSpan = log(800.0) - firstLogBin
    var edges = [Int]()
    edges.reserveCapacity(bandCount + 1)
    for index in 0...bandCount {
      let position = firstLogBin + logBinSpan * Double(index) / Double(bandCount)
      edges.append(Int(floor(exp(position))))
    }
    for band in 0..<bandCount {
      let low = min(n / 2 - 1, edges[band])
      let high = min(n / 2, max(low + 1, edges[band + 1]))
      var peak: Float = 0
      if high > low { for bin in low..<high { peak = max(peak, magnitudes[bin]) } }
      // Compensate for the unscaled Hann-windowed transform.
      let amplitude = sqrt(max(0, peak)) * (4.0 / Float(n))
      let target = pow(min(1, amplitude / 0.5), 0.65)
      smoothed[band] =
        target > smoothed[band]
        ? smoothed[band] * 0.45 + target * 0.55
        : smoothed[band] * 0.78 + target * 0.22
    }
    publishIfDue()
  }

  private func publishIfDue() {
    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastPublish >= 1.0 / 15.0 else { return }
    lastPublish = now
    let snapshot = smoothed.map { CGFloat(max(0.02, $0)) }
    DispatchQueue.main.async { self.levels = snapshot }
  }
}

private final class SystemAudioTap {
  private let handler: ([Float]) -> Void
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private var aggregateID = AudioObjectID(kAudioObjectUnknown)
  private var ioProcID: AudioDeviceIOProcID?

  init(handler: @escaping ([Float]) -> Void) { self.handler = handler }

  func start() throws {
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    description.name = "SpectrumBar system audio"
    description.isPrivate = true
    description.muteBehavior = .unmuted
    try check(AudioHardwareCreateProcessTap(description, &tapID), "Core Audio tapを作成できません")

    var uidAddress = AudioObjectPropertyAddress(
      mSelector: kAudioTapPropertyUID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var tapUID: CFString = "" as CFString
    var uidSize = UInt32(MemoryLayout<CFString>.size)
    let uidStatus = withUnsafeMutablePointer(to: &tapUID) {
      AudioObjectGetPropertyData(tapID, &uidAddress, 0, nil, &uidSize, $0)
    }
    try check(uidStatus, "音声tapのUIDを取得できません")

    let tapList: [[String: Any]] = [
      [
        kAudioSubTapUIDKey: tapUID as String,
        kAudioSubTapDriftCompensationKey: true,
      ]
    ]
    let aggregateDescription: [String: Any] = [
      kAudioAggregateDeviceNameKey: "SpectrumBar private tap",
      kAudioAggregateDeviceUIDKey: "com.example.SpectrumBar.tap.\(UUID().uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapListKey: tapList,
      kAudioAggregateDeviceTapAutoStartKey: false,
    ]
    try check(
      AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID),
      "aggregate deviceを作成できません")

    let queue = DispatchQueue(label: "SpectrumBar.audio-io", qos: .userInitiated)
    let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) {
      [weak self] _, inputData, _, _, _ in
      if let samples = Self.copyMonoFloatSamples(inputData) { self?.handler(samples) }
    }
    try check(ioStatus, "音声IOを作成できません")
    try check(AudioDeviceStart(aggregateID, ioProcID), "システム音声を開始できません（許可を確認してください）")
  }

  func stop() {
    if aggregateID != kAudioObjectUnknown, let ioProcID { AudioDeviceStop(aggregateID, ioProcID) }
    if let ioProcID {
      AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
      self.ioProcID = nil
    }
    if aggregateID != kAudioObjectUnknown {
      AudioHardwareDestroyAggregateDevice(aggregateID)
      aggregateID = kAudioObjectUnknown
    }
    if tapID != kAudioObjectUnknown {
      AudioHardwareDestroyProcessTap(tapID)
      tapID = kAudioObjectUnknown
    }
  }

  deinit { stop() }

  private static func copyMonoFloatSamples(_ list: UnsafePointer<AudioBufferList>) -> [Float]? {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard let first = buffers.first, let firstData = first.mData else { return nil }
    let channels = max(1, Int(first.mNumberChannels))
    let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
    guard frames > 0 else { return nil }
    var mono = [Float](repeating: 0, count: frames)
    if buffers.count == 1 {
      let samples = firstData.assumingMemoryBound(to: Float.self)
      for frame in 0..<frames {
        var sum: Float = 0
        for channel in 0..<channels { sum += samples[frame * channels + channel] }
        mono[frame] = sum / Float(channels)
      }
    } else {
      let channelBuffers = min(channels, buffers.count)
      for channel in 0..<channelBuffers {
        guard let data = buffers[channel].mData else { continue }
        let samples = data.assumingMemoryBound(to: Float.self)
        let count = min(frames, Int(buffers[channel].mDataByteSize) / MemoryLayout<Float>.size)
        for frame in 0..<count { mono[frame] += samples[frame] / Float(channelBuffers) }
      }
    }
    return mono
  }

  private func check(_ status: OSStatus, _ message: String) throws {
    guard status == noErr else {
      throw NSError(
        domain: "SpectrumBar.CoreAudio", code: Int(status),
        userInfo: [NSLocalizedDescriptionKey: "\(message) (\(status))"])
    }
  }
}
