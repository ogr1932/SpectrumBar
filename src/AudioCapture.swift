import AudioToolbox
import CoreAudio
import Foundation

/// A fixed-size sample ring shared by the Core Audio callback and the analyzer.
/// Audio buffers are mixed directly into this storage, so capture never creates
/// a temporary Swift array or queues one closure per device callback.
final class AudioSampleRingBuffer {
  private var samples: [Float]
  private var writeIndex = 0
  private var storedCount = 0
  private var channelCount = 0
  private var interleaved = true
  private let lock = NSLock()

  init(capacity: Int = 32_768) {
    samples = Array(repeating: 0, count: capacity)
  }

  func reset() {
    lock.lock()
    writeIndex = 0
    storedCount = 0
    lock.unlock()
  }

  func configure(channels: Int, interleaved: Bool) {
    lock.lock()
    channelCount = channels
    self.interleaved = interleaved
    writeIndex = 0
    storedCount = 0
    lock.unlock()
  }

  func append(_ list: UnsafePointer<AudioBufferList>) {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard !buffers.isEmpty else { return }

    // Never make the device callback wait while analysis copies its window.
    guard lock.try() else { return }
    defer { lock.unlock() }

    let expectedChannels = channelCount
    guard expectedChannels > 0 else { return }

    if interleaved {
      guard buffers.count == 1,
        Int(buffers[0].mNumberChannels) == expectedChannels,
        let data = buffers[0].mData
      else { return }
      let channelSamples = data.assumingMemoryBound(to: Float.self)
      let frameCount = Int(buffers[0].mDataByteSize)
        / (MemoryLayout<Float>.size * expectedChannels)
      for frame in 0..<frameCount {
        var mixed: Float = 0
        for channel in 0..<expectedChannels {
          mixed += channelSamples[frame * expectedChannels + channel]
        }
        store(mixed / Float(expectedChannels))
      }
      return
    }

    guard buffers.count == expectedChannels else { return }
    var frameCount = Int.max
    for buffer in buffers {
      guard buffer.mNumberChannels == 1, buffer.mData != nil else { return }
      frameCount = min(
        frameCount,
        Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
    }
    guard frameCount > 0 else { return }

    for frame in 0..<frameCount {
      var mixed: Float = 0
      for buffer in buffers {
        let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
        mixed += samples[frame]
      }
      store(mixed / Float(expectedChannels))
    }
  }

  /// Copies the newest window into an already allocated analysis buffer.
  func copyLatest(into destination: inout [Float]) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !destination.isEmpty, storedCount >= destination.count else { return false }

    let requestedCount = destination.count
    let start = (writeIndex - requestedCount + samples.count) % samples.count
    destination.withUnsafeMutableBufferPointer { output in
      guard let baseAddress = output.baseAddress else { return }
      for offset in 0..<requestedCount {
        baseAddress[offset] = samples[(start + offset) % samples.count]
      }
    }
    return true
  }

  private func store(_ sample: Float) {
    samples[writeIndex] = sample
    writeIndex = (writeIndex + 1) % samples.count
    storedCount = min(storedCount + 1, samples.count)
  }
}

protocol AudioCaptureSource: AnyObject {
  func start() throws -> Double
  func stop()
}

/// Captures the system output using the macOS Core Audio process tap API.
final class SystemAudioTap: AudioCaptureSource {
  private let sampleBuffer: AudioSampleRingBuffer
  private var tapID = AudioObjectID(kAudioObjectUnknown)
  private var aggregateID = AudioObjectID(kAudioObjectUnknown)
  private var ioProcID: AudioDeviceIOProcID?

  init(sampleBuffer: AudioSampleRingBuffer) {
    self.sampleBuffer = sampleBuffer
  }

  func start() throws -> Double {
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    description.name = "SpectrumBar system audio"
    description.isPrivate = true
    description.muteBehavior = .unmuted
    try check(AudioHardwareCreateProcessTap(description, &tapID), "Core Audio tapを作成できません")

    let format = try readTapFormat()
    try validate(format)
    sampleBuffer.configure(
      channels: Int(format.mChannelsPerFrame),
      interleaved: format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0)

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

    let aggregateDescription: [String: Any] = [
      kAudioAggregateDeviceNameKey: "SpectrumBar private tap",
      kAudioAggregateDeviceUIDKey: "com.example.SpectrumBar.tap.\(UUID().uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapListKey: [[
        kAudioSubTapUIDKey: tapUID as String,
        kAudioSubTapDriftCompensationKey: true,
      ]],
      kAudioAggregateDeviceTapAutoStartKey: false,
    ]
    try check(
      AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID),
      "aggregate deviceを作成できません")

    let queue = DispatchQueue(label: "SpectrumBar.audio-io", qos: .userInitiated)
    let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) {
      [weak self] _, inputData, _, _, _ in
      self?.sampleBuffer.append(inputData)
    }
    try check(ioStatus, "音声IOを作成できません")
    try check(AudioDeviceStart(aggregateID, ioProcID), "システム音声を開始できません（許可を確認してください）")
    return format.mSampleRate
  }

  func stop() {
    if aggregateID != kAudioObjectUnknown, let ioProcID {
      AudioDeviceStop(aggregateID, ioProcID)
    }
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

  private func readTapFormat() throws -> AudioStreamBasicDescription {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioTapPropertyFormat,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    let status = withUnsafeMutablePointer(to: &format) {
      AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, $0)
    }
    try check(status, "Core Audio tapの音声形式を取得できません")
    guard size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size) else {
      throw NSError(
        domain: "SpectrumBar.CoreAudio", code: -1,
        userInfo: [NSLocalizedDescriptionKey: "Core Audio tapの音声形式が不完全です"])
    }
    return format
  }

  private func validate(_ format: AudioStreamBasicDescription) throws {
    let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    let expectedBytesPerFrame = MemoryLayout<Float>.size
      * (nonInterleaved ? 1 : Int(format.mChannelsPerFrame))
    let supported = format.mFormatID == kAudioFormatLinearPCM
      && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
      && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
      && format.mBitsPerChannel == 32
      && format.mChannelsPerFrame > 0
      && format.mBytesPerFrame == UInt32(expectedBytesPerFrame)
      && format.mSampleRate > 0
    guard supported else {
      throw NSError(
        domain: "SpectrumBar.CoreAudio", code: -2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "未対応の音声形式です（Linear PCM Float32が必要です。形式: \(format.mFormatID), \(format.mBitsPerChannel) bit, \(format.mChannelsPerFrame) ch）"
        ])
    }
  }

  private func check(_ status: OSStatus, _ message: String) throws {
    guard status == noErr else {
      throw NSError(
        domain: "SpectrumBar.CoreAudio", code: Int(status),
        userInfo: [NSLocalizedDescriptionKey: "\(message) (\(status))"])
    }
  }
}
