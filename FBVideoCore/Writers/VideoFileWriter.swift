/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import CoreMedia
import FBControlCore
import Foundation
import os

private enum VideoFileWriterError: Error {
  case cannotAddFileOutput(filePath: String)
  case audioOutputPathWithoutAudio
  case audioConnectionUnavailable(filePath: String)
  case cannotAddAudioOutput(filePath: String)
  case failedToRemoveExistingVideo(filePath: String, cause: any Error)
  case failedToCreateAuxiliaryDirectory(filePath: String, cause: any Error)
}

extension VideoFileWriterError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .cannotAddFileOutput(let filePath):
      return "Cannot add File Output to session for \(filePath)"
    case .audioOutputPathWithoutAudio:
      return "A WAV output path requires audio recording"
    case .audioConnectionUnavailable(let filePath):
      return "Capture session has no audio connection for \(filePath)"
    case .cannotAddAudioOutput(let filePath):
      return "Cannot add Audio Data Output to session for \(filePath)"
    case .failedToRemoveExistingVideo(let filePath, _):
      return "Failed to remove existing device video at \(filePath)"
    case .failedToCreateAuxiliaryDirectory(let filePath, _):
      return "Failed to create auxiliary directory for device video at \(filePath)"
    }
  }

  var failureReason: String? {
    switch self {
    case .cannotAddFileOutput, .audioOutputPathWithoutAudio, .audioConnectionUnavailable, .cannotAddAudioOutput:
      return nil
    case .failedToRemoveExistingVideo(_, let cause), .failedToCreateAuxiliaryDirectory(_, let cause):
      return cause.localizedDescription
    }
  }
}

/// Captures uncompressed audio sample buffers from `AVCaptureAudioDataOutput` into a two-channel
/// 32-bit IEEE float WAV file, matching `AudioCaptureMixer`'s format.
final class DeviceAudioWAVCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {

  private struct State {
    var isRecording = false
    var fileHandle: FileHandle?
    var sampleRate: Double = 0
    var firstSamplePTS: CMTime?
    var framesWritten = 0
    var dataBytesWritten = 0
    var writeFailed = false
    var failures: [String] = []
  }

  private static let wavHeaderSize = 44
  private static let channels = 2
  private static let bytesPerFrame = channels * MemoryLayout<Float>.size
  private static let maximumDataBytes = Int(UInt32.max) - wavHeaderSize
  /// A WAV header stores the bytes per second in 32 bits.
  private static let maximumSampleRate = Double(UInt32.max / UInt32(bytesPerFrame))

  let queue = DispatchQueue(label: "com.facebook.idb.device-audio-wav-capture")
  private let outputPath: String?
  private let logger: any ControlCoreLogger
  private let state = OSAllocatedUnfairLock(initialState: State())

  init(outputPath: String?, logger: any ControlCoreLogger) {
    self.outputPath = outputPath
    self.logger = logger
    super.init()
  }

  private func recordFailure(_ message: String) {
    let isNew = state.withLock { state in
      guard !state.failures.contains(message) else { return false }
      state.failures.append(message)
      return true
    }
    if isNew {
      logger.error().log(message)
    }
  }

  func beginRecording() {
    state.withLock { $0.isRecording = true }
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard state.withLock({ $0.isRecording && !$0.writeFailed }) else { return }
    append(sampleBuffer: sampleBuffer)
  }

  func append(sampleBuffer: CMSampleBuffer) {
    let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
    guard frameCount > 0,
      let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
      let asbdPointer = unsafe CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
    else {
      return
    }
    let asbd = unsafe asbdPointer.pointee
    guard asbd.mChannelsPerFrame > 0 else { return }

    let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    let channelCount = Int(asbd.mChannelsPerFrame)

    var neededSize = 0
    let probeStatus = unsafe CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer,
      bufferListSizeNeededOut: &neededSize,
      bufferListOut: nil,
      bufferListSize: 0,
      blockBufferAllocator: nil,
      blockBufferMemoryAllocator: nil,
      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
      blockBufferOut: nil)
    guard probeStatus == noErr, neededSize > 0 else {
      recordFailure("Failed to inspect audio sample buffer layout (status \(probeStatus))")
      return
    }
    let listAlignment = MemoryLayout<AudioBufferList>.alignment
    let rawList = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: listAlignment)
    defer { unsafe rawList.deallocate() }
    let bufferList = unsafe rawList.bindMemory(to: AudioBufferList.self, capacity: 1)
    var blockBuffer: CMBlockBuffer?
    let status = unsafe CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer,
      bufferListSizeNeededOut: nil,
      bufferListOut: bufferList,
      bufferListSize: neededSize,
      blockBufferAllocator: nil,
      blockBufferMemoryAllocator: nil,
      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
      blockBufferOut: &blockBuffer)
    guard status == noErr else {
      recordFailure("Failed to read audio sample buffer (status \(status))")
      return
    }
    let rawBuffers: [Data] = unsafe UnsafeMutableAudioBufferListPointer(bufferList).compactMap { buffer in
      guard let ptr = unsafe buffer.mData, unsafe buffer.mDataByteSize > 0 else { return nil }
      return unsafe Data(bytes: ptr, count: Int(buffer.mDataByteSize))
    }
    guard !rawBuffers.isEmpty else { return }

    func loadFloats(from data: Data, maxCount: Int) -> [Float] {
      let count = min(maxCount, data.count / MemoryLayout<Float>.size)
      guard count > 0 else { return [] }
      return unsafe data.withUnsafeBytes { raw in
        let typed = unsafe raw.bindMemory(to: Float.self)
        return (0..<count).map { unsafe typed[$0] }
      }
    }

    func loadInt16s(from data: Data, maxCount: Int) -> [Int16] {
      let count = min(maxCount, data.count / MemoryLayout<Int16>.size)
      guard count > 0 else { return [] }
      return unsafe data.withUnsafeBytes { raw in
        let typed = unsafe raw.bindMemory(to: Int16.self)
        return (0..<count).map { unsafe typed[$0] }
      }
    }

    let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    if isFloat && asbd.mBitsPerChannel == 32 {
      if isNonInterleaved {
        let left = loadFloats(from: rawBuffers[0], maxCount: frameCount)
        let right = rawBuffers.count > 1 ? loadFloats(from: rawBuffers[1], maxCount: left.count) : left
        appendNonInterleavedFloat32(
          left: left, right: right, sampleRate: asbd.mSampleRate, presentationTime: presentationTime)
      } else {
        let samples = loadFloats(from: rawBuffers[0], maxCount: frameCount * channelCount)
        appendInterleavedFloat32(
          samples: samples, channels: channelCount, sampleRate: asbd.mSampleRate, presentationTime: presentationTime)
      }
    } else if !isFloat && asbd.mBitsPerChannel == 16 {
      if isNonInterleaved {
        let left = loadInt16s(from: rawBuffers[0], maxCount: frameCount)
        let right = rawBuffers.count > 1 ? loadInt16s(from: rawBuffers[1], maxCount: left.count) : left
        appendNonInterleavedInt16(
          left: left, right: right, sampleRate: asbd.mSampleRate, presentationTime: presentationTime)
      } else {
        let samples = loadInt16s(from: rawBuffers[0], maxCount: frameCount * channelCount)
        appendInterleavedInt16(
          samples: samples, channels: channelCount, sampleRate: asbd.mSampleRate, presentationTime: presentationTime)
      }
    } else {
      recordFailure(
        "Unsupported audio PCM format (formatID=\(asbd.mFormatID), bits=\(asbd.mBitsPerChannel), flags=\(asbd.mFormatFlags), channels=\(asbd.mChannelsPerFrame))")
    }
  }

  func appendNonInterleavedFloat32(
    left: [Float], right: [Float], sampleRate: Double, presentationTime: CMTime = .invalid
  ) {
    let count = min(left.count, right.count)
    guard count > 0 else { return }
    var stereo: [Float] = []
    stereo.reserveCapacity(count * Self.channels)
    for i in 0..<count {
      stereo.append(left[i])
      stereo.append(right[i])
    }
    write(stereo, sampleRate: sampleRate, presentationTime: presentationTime)
  }

  func appendInterleavedFloat32(
    samples: [Float], channels: Int, sampleRate: Double, presentationTime: CMTime = .invalid
  ) {
    guard channels > 0 else { return }
    let count = samples.count / channels
    guard count > 0 else { return }
    var stereo: [Float] = []
    stereo.reserveCapacity(count * Self.channels)
    for i in 0..<count {
      let l = samples[i * channels]
      let r = channels > 1 ? samples[i * channels + 1] : l
      stereo.append(l)
      stereo.append(r)
    }
    write(stereo, sampleRate: sampleRate, presentationTime: presentationTime)
  }

  func appendNonInterleavedInt16(
    left: [Int16], right: [Int16], sampleRate: Double, presentationTime: CMTime = .invalid
  ) {
    let count = min(left.count, right.count)
    guard count > 0 else { return }
    let scale: Float = 1.0 / 32768.0
    var stereo: [Float] = []
    stereo.reserveCapacity(count * Self.channels)
    for i in 0..<count {
      stereo.append(Float(left[i]) * scale)
      stereo.append(Float(right[i]) * scale)
    }
    write(stereo, sampleRate: sampleRate, presentationTime: presentationTime)
  }

  func appendInterleavedInt16(
    samples: [Int16], channels: Int, sampleRate: Double, presentationTime: CMTime = .invalid
  ) {
    guard channels > 0 else { return }
    let count = samples.count / channels
    guard count > 0 else { return }
    let scale: Float = 1.0 / 32768.0
    var stereo: [Float] = []
    stereo.reserveCapacity(count * Self.channels)
    for i in 0..<count {
      let l = Float(samples[i * channels]) * scale
      let r = channels > 1 ? Float(samples[i * channels + 1]) * scale : l
      stereo.append(l)
      stereo.append(r)
    }
    write(stereo, sampleRate: sampleRate, presentationTime: presentationTime)
  }

  private func write(_ stereo: [Float], sampleRate: Double, presentationTime: CMTime) {
    dispatchPrecondition(condition: .onQueue(queue))
    let snapshot = state.withLock { $0 }
    guard snapshot.isRecording, !snapshot.writeFailed else { return }
    guard sampleRate >= 1, sampleRate <= Self.maximumSampleRate else {
      recordFailure("Dropped audio with an unsupported sample rate of \(sampleRate) Hz")
      return
    }
    if snapshot.sampleRate == 0 {
      state.withLock { $0.sampleRate = sampleRate }
    } else if snapshot.sampleRate != sampleRate {
      recordFailure("Dropped audio after sample rate changed from \(snapshot.sampleRate) Hz to \(sampleRate) Hz")
      return
    }
    let count = stereo.count / Self.channels
    let chunkBytes = count * Self.bytesPerFrame
    guard snapshot.dataBytesWritten <= Self.maximumDataBytes - chunkBytes else {
      recordFailure("Dropped audio after reaching the 4 GiB WAV size limit")
      return
    }

    if let outputPath {
      var handle = snapshot.fileHandle
      if handle == nil {
        do {
          try FileManager.default.createDirectory(
            atPath: (outputPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true,
            attributes: nil)
          FileManager.default.createFile(atPath: outputPath, contents: nil, attributes: [.posixPermissions: 0o600])
          let openedHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: outputPath))
          state.withLock { $0.fileHandle = openedHandle }
          try openedHandle.write(contentsOf: Self.wavHeader(dataBytes: 0, rate: sampleRate))
          handle = openedHandle
        } catch {
          state.withLock { $0.writeFailed = true }
          recordFailure("Could not open device audio WAV at \(outputPath): \(error.localizedDescription)")
          return
        }
      }
      do {
        try stereo.withUnsafeBytes { bytes in
          try unsafe handle?.write(contentsOf: bytes)
        }
      } catch {
        state.withLock { $0.writeFailed = true }
        recordFailure("Could not write device audio WAV at \(outputPath): \(error.localizedDescription)")
        return
      }
    }

    state.withLock { state in
      if state.framesWritten == 0 && presentationTime.isNumeric {
        state.firstSamplePTS = presentationTime
      }
      state.framesWritten += count
      state.dataBytesWritten += chunkBytes
    }
  }

  func finish(recordingStartTime: CMTime?) async -> EmbeddedRecordedAudio {
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        continuation.resume(returning: finishRecording(recordingStartTime: recordingStartTime))
      }
    }
  }

  private func finishRecording(recordingStartTime: CMTime?) -> EmbeddedRecordedAudio {
    let snapshot = state.withLock { state in
      state.isRecording = false
      let snapshot = state
      state.fileHandle = nil
      return snapshot
    }
    var keptPath: String?
    if let handle = snapshot.fileHandle {
      if snapshot.framesWritten > 0 && !snapshot.writeFailed, let outputPath {
        do {
          try handle.seek(toOffset: 0)
          try handle.write(contentsOf: Self.wavHeader(dataBytes: snapshot.dataBytesWritten, rate: snapshot.sampleRate))
          try handle.close()
          keptPath = outputPath
        } catch {
          recordFailure("Could not finalize device audio WAV at \(outputPath): \(error.localizedDescription)")
          try? handle.close()
          try? FileManager.default.removeItem(atPath: outputPath)
        }
      } else {
        try? handle.close()
        if let outputPath {
          try? FileManager.default.removeItem(atPath: outputPath)
        }
      }
    }
    var offset: Double?
    if snapshot.framesWritten > 0 {
      if let firstSamplePTS = snapshot.firstSamplePTS, let recordingStartTime {
        let seconds = CMTimeSubtract(firstSamplePTS, recordingStartTime).seconds
        offset = seconds.isFinite ? seconds : nil
      }
      if offset == nil {
        recordFailure("Could not measure WAV start offset against capture clock")
      }
    }
    return EmbeddedRecordedAudio(
      wavPath: keptPath,
      sampleRate: snapshot.sampleRate,
      frames: snapshot.framesWritten,
      offset: offset,
      failures: state.withLock { $0.failures })
  }

  static func wavHeader(dataBytes: Int, rate: Double) -> Data {
    var data = Data()
    func append<Value: FixedWidthInteger>(_ value: Value) {
      withUnsafeBytes(of: value.littleEndian) { unsafe data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36 + dataBytes))
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    append(UInt32(16))
    append(UInt16(3)) // IEEE float
    append(UInt16(channels))
    append(UInt32(rate))
    append(UInt32(Int(rate) * bytesPerFrame))
    append(UInt16(bytesPerFrame))
    append(UInt16(32))
    data.append(contentsOf: Array("data".utf8))
    append(UInt32(dataBytes))
    return data
  }
}

/// Writes an `AVCaptureSession` to a movie file via `AVCaptureMovieFileOutput`.
public final class VideoFileWriter: NSObject, AVCaptureFileOutputRecordingDelegate {

  private static let audioBitRate = 256_000

  private let session: AVCaptureSession
  private let output: AVCaptureMovieFileOutput
  private let audioCapture: DeviceAudioWAVCapture?
  private let logger: any ControlCoreLogger
  private let outputURL: URL
  private let started = AsyncEvent<Void>()
  private let finished = AsyncEvent<Void>()
  private let finishError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
  private let recordingStartTime = OSAllocatedUnfairLock<CMTime?>(initialState: nil)
  private let recordedAudio = OSAllocatedUnfairLock<EmbeddedRecordedAudio?>(initialState: nil)

  /// Adds a movie file output to `session` that will write to `filePath`.
  /// When `recordAudio` is true, enables the session's audio connection (256 kbps stereo AAC) and
  /// attaches an `AVCaptureAudioDataOutput` to capture uncompressed PCM (writing a 2-channel 32-bit
  /// float WAV to `audioOutputPath` when given). When false, disables any audio connection so the
  /// recording carries video only.
  public convenience init(
    session: AVCaptureSession,
    filePath: String,
    recordAudio: Bool = false,
    audioOutputPath: String? = nil,
    logger: any ControlCoreLogger
  ) throws {
    guard recordAudio || audioOutputPath == nil else {
      throw VideoFileWriterError.audioOutputPathWithoutAudio
    }
    let output = AVCaptureMovieFileOutput()
    if !session.canAddOutput(output) {
      throw VideoFileWriterError.cannotAddFileOutput(filePath: filePath)
    }
    session.addOutput(output)
    var audioCapture: DeviceAudioWAVCapture?
    if recordAudio {
      guard let audioConnection = output.connection(with: .audio) else {
        session.removeOutput(output)
        throw VideoFileWriterError.audioConnectionUnavailable(filePath: filePath)
      }
      audioConnection.isEnabled = true
      output.setOutputSettings(
        [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVEncoderBitRateKey: Self.audioBitRate,
          AVNumberOfChannelsKey: 2,
          AVSampleRateKey: 48_000,
        ],
        for: audioConnection)
      let capture = DeviceAudioWAVCapture(outputPath: audioOutputPath, logger: logger)
      let audioOutput = AVCaptureAudioDataOutput()
      audioOutput.audioSettings = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVNumberOfChannelsKey: 2,
      ]
      audioOutput.setSampleBufferDelegate(capture, queue: capture.queue)
      guard session.canAddOutput(audioOutput) else {
        session.removeOutput(output)
        throw VideoFileWriterError.cannotAddAudioOutput(filePath: filePath)
      }
      session.addOutput(audioOutput)
      audioCapture = capture
    } else {
      output.connection(with: .audio)?.isEnabled = false
    }
    self.init(
      session: session, output: output, audioCapture: audioCapture, filePath: filePath, logger: logger)
  }

  init(
    session: AVCaptureSession,
    output: AVCaptureMovieFileOutput,
    audioCapture: DeviceAudioWAVCapture? = nil,
    filePath: String,
    logger: any ControlCoreLogger
  ) {
    self.session = session
    self.output = output
    self.audioCapture = audioCapture
    self.outputURL = URL(fileURLWithPath: filePath)
    self.logger = logger
    super.init()
  }

  public var embeddedAudio: EmbeddedRecordedAudio? {
    recordedAudio.withLock { $0 }
  }

  public func start() async throws {
    try await startWriting()
  }

  public func stop() async throws -> URL {
    try await stopWriting()
    return outputURL
  }

  private var filePath: String {
    outputURL.path
  }

  private func startWriting() async throws {
    if FileManager.default.fileExists(atPath: filePath) {
      logger.log("File already exists at \(filePath), deleting")
      do {
        try FileManager.default.removeItem(atPath: filePath)
      } catch {
        throw VideoFileWriterError.failedToRemoveExistingVideo(filePath: filePath, cause: error)
      }
      logger.log("Removed video file at \(filePath)")
    }
    do {
      try FileManager.default.createDirectory(atPath: (filePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: nil)
    } catch {
      throw VideoFileWriterError.failedToCreateAuxiliaryDirectory(filePath: filePath, cause: error)
    }
    session.startRunning()
    // Start capturing WAV buffers before startRecording so the first frames aren't missed.
    audioCapture?.beginRecording()
    output.startRecording(to: outputURL, recordingDelegate: self)
    logger.log("Started Video Session for Device Video at file \(filePath)")
    try await started.waitIgnoringCancellation()
  }

  private func stopWriting() async throws {
    output.stopRecording()
    session.stopRunning()
    try await finished.waitIgnoringCancellation()
    if let error = finishError.withLock({ $0 }) {
      _ = await audioCapture?.finish(recordingStartTime: nil)
      throw error
    }
    if let audioCapture {
      let startTime = recordingStartTime.withLock { $0 }
      let audio = await audioCapture.finish(recordingStartTime: startTime)
      recordedAudio.withLock { $0 = audio }
    }
  }

  static func recordingFinishedSuccessfully(_ error: any Error) -> Bool {
    ((error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
  }

  // MARK: - AVCaptureFileOutputRecordingDelegate

  public func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
    let startTime = session.synchronizationClock.map { CMClockGetTime($0) }
    recordingStartTime.withLock { $0 = startTime }
    logger.log("Did Start Recording at \(filePath)")
    started.happen()
  }

  public func fileOutput(_ output: AVCaptureFileOutput, didPauseRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
    logger.log("Did Pause Recording at \(filePath)")
  }

  public func fileOutput(_ output: AVCaptureFileOutput, willFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: (any Error)?) {
    logger.log("Will Finish Recording at \(filePath)")
  }

  public func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: (any Error)?) {
    if let error, !Self.recordingFinishedSuccessfully(error) {
      logger.error().log("Failed to finish recording at \(filePath): \(error)")
      finishError.withLock { $0 = error }
    } else {
      logger.log("Did Finish Recording at \(filePath)")
    }
    finished.happen()
  }

  public func fileOutput(_ output: AVCaptureFileOutput, didResumeRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
    logger.log("Did Resume Recording at \(filePath)")
  }
}
