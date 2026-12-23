/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import CoreMedia
import FBControlCore
@testable import FBVideoCore
import Foundation
import Testing

@Suite
struct VideoFileWriterTests {

  private let logger = ControlCoreGlobalConfiguration.systemLogger(writingToStderr: false, debugLogging: false)

  private func temporaryDirectory() throws -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("video-file-writer-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func readFloat32WAVSamples(at path: String) throws -> (sampleRate: UInt32, channels: UInt16, bits: UInt16, format: UInt16, samples: [Float]) {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    #expect(data.count >= 44)
    #expect(String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
    #expect(String(data: data.subdata(in: 8..<16), encoding: .ascii) == "WAVEfmt ")
    #expect(String(data: data.subdata(in: 36..<40), encoding: .ascii) == "data")

    func u16(_ offset: Int) -> UInt16 {
      data.subdata(in: offset..<(offset + 2)).withUnsafeBytes { unsafe $0.load(as: UInt16.self).littleEndian }
    }
    func u32(_ offset: Int) -> UInt32 {
      data.subdata(in: offset..<(offset + 4)).withUnsafeBytes { unsafe $0.load(as: UInt32.self).littleEndian }
    }

    let riffSize = u32(4)
    let format = u16(20)
    let channels = u16(22)
    let sampleRate = u32(24)
    let bits = u16(34)
    let dataBytes = u32(40)
    #expect(Int(dataBytes) == data.count - 44)
    #expect(riffSize == 36 + dataBytes)

    let payload = data.subdata(in: 44..<data.count)
    let floatCount = payload.count / MemoryLayout<Float>.size
    let samples: [Float] = payload.withUnsafeBytes { raw in
      let buf = unsafe raw.bindMemory(to: Float.self)
      return (0..<floatCount).map { unsafe buf[$0] }
    }
    return (sampleRate, channels, bits, format, samples)
  }

  @Test
  func capturesNonInterleavedStereoFloat32IntoIEEEFloatWAV() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let wavPath = dir.appendingPathComponent("device.wav").path

    let capture = DeviceAudioWAVCapture(outputPath: wavPath, logger: logger)
    capture.beginRecording()
    let left: [Float] = [0.25, -0.5, 0.75]
    let right: [Float] = [-0.25, 0.5, -0.75]
    let startTime = CMTime(value: 1000, timescale: 1000)
    let firstPTS = CMTime(value: 1085, timescale: 1000)
    capture.queue.sync {
      capture.appendNonInterleavedFloat32(left: left, right: right, sampleRate: 48_000, presentationTime: firstPTS)
    }
    let result = await capture.finish(recordingStartTime: startTime)

    #expect(result == EmbeddedRecordedAudio(wavPath: wavPath, sampleRate: 48_000, frames: 3, offset: 0.085))
    let wav = try readFloat32WAVSamples(at: wavPath)
    #expect(wav.format == 3)
    #expect(wav.channels == 2)
    #expect(wav.bits == 32)
    #expect(wav.sampleRate == 48_000)
    #expect(wav.samples == [0.25, -0.25, -0.5, 0.5, 0.75, -0.75])
  }

  @Test
  func capturesInterleavedMonoAndInt16PCMAsStereoFloat32WAV() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let wavPath = dir.appendingPathComponent("mono.wav").path

    let capture = DeviceAudioWAVCapture(outputPath: wavPath, logger: logger)
    capture.beginRecording()
    let mono: [Float] = [0.5, -0.25]
    let int16Stereo: [Int16] = [16_384, -16_384]
    let startTime = CMTime(value: 2000, timescale: 1000)
    let preStartPTS = CMTime(value: 1960, timescale: 1000)
    capture.queue.sync {
      capture.appendInterleavedFloat32(samples: mono, channels: 1, sampleRate: 48_000, presentationTime: preStartPTS)
      capture.appendInterleavedInt16(samples: int16Stereo, channels: 2, sampleRate: 48_000)
    }
    let result = await capture.finish(recordingStartTime: startTime)

    #expect(result.frames == 3)
    #expect(result.offset == -0.04)
    #expect(result.failures.isEmpty)
    let wav = try readFloat32WAVSamples(at: wavPath)
    #expect(wav.samples == [0.5, 0.5, -0.25, -0.25, 0.5, -0.5])
  }

  @Test
  func emptyOrNilPathCaptureCreatesNoWAVFile() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let emptyPath = dir.appendingPathComponent("empty.wav").path

    let empty = DeviceAudioWAVCapture(outputPath: emptyPath, logger: logger)
    let emptyResult = await empty.finish(recordingStartTime: CMTime(value: 1000, timescale: 1000))
    #expect(emptyResult == EmbeddedRecordedAudio(wavPath: nil, sampleRate: 0, frames: 0, offset: nil))
    #expect(!FileManager.default.fileExists(atPath: emptyPath))

    let metadataOnly = DeviceAudioWAVCapture(outputPath: nil, logger: logger)
    metadataOnly.beginRecording()
    let samples: [Float] = [0.1, 0.2, 0.3, 0.4]
    let startTime = CMTime(value: 1000, timescale: 1000)
    let firstPTS = CMTime(value: 1050, timescale: 1000)
    metadataOnly.queue.sync {
      metadataOnly.appendInterleavedFloat32(samples: samples, channels: 2, sampleRate: 48_000, presentationTime: firstPTS)
    }
    let metadataResult = await metadataOnly.finish(recordingStartTime: startTime)
    #expect(metadataResult == EmbeddedRecordedAudio(wavPath: nil, sampleRate: 48_000, frames: 2, offset: 0.05))
  }

  @Test
  func finishesQueuedAudioAndIgnoresLaterSamples() async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let wavPath = dir.appendingPathComponent("tail.wav").path
    let capture = DeviceAudioWAVCapture(outputPath: wavPath, logger: logger)
    let startTime = CMTime(value: 1, timescale: 1)
    capture.beginRecording()
    capture.queue.async {
      capture.appendInterleavedFloat32(samples: [0.25, -0.25], channels: 2, sampleRate: 48_000, presentationTime: startTime)
      capture.appendInterleavedFloat32(samples: [0.5, -0.5], channels: 2, sampleRate: 48_000)
    }

    let result = await capture.finish(recordingStartTime: startTime)
    capture.queue.sync {
      capture.appendInterleavedFloat32(samples: [0.75, -0.75], channels: 2, sampleRate: 48_000)
    }

    #expect(result == EmbeddedRecordedAudio(wavPath: wavPath, sampleRate: 48_000, frames: 2, offset: 0))
    let wav = try readFloat32WAVSamples(at: wavPath)
    #expect(wav.samples == [0.25, -0.25, 0.5, -0.5])
  }

  @Test
  func offsetIsUnknownWhenTheFirstBufferHasNoTimestamp() async {
    let capture = DeviceAudioWAVCapture(outputPath: nil, logger: logger)
    let startTime = CMTime(value: 1, timescale: 1)
    capture.beginRecording()
    capture.queue.sync {
      capture.appendInterleavedFloat32(samples: [0.1, 0.2], channels: 2, sampleRate: 48_000)
      capture.appendInterleavedFloat32(samples: [0.3, 0.4], channels: 2, sampleRate: 48_000, presentationTime: startTime)
    }
    let result = await capture.finish(recordingStartTime: startTime)
    #expect(result.frames == 2)
    #expect(result.offset == nil)
    #expect(result.failures.count == 1)
  }

  @Test
  func recordsFailureOnSampleRateChangeAndMissingTimestamps() async {
    let capture = DeviceAudioWAVCapture(outputPath: nil, logger: logger)
    capture.beginRecording()
    capture.queue.sync {
      capture.appendInterleavedFloat32(samples: [0.1, 0.2], channels: 2, sampleRate: 48_000)
      capture.appendInterleavedFloat32(samples: [0.3, 0.4], channels: 2, sampleRate: 44_100)
    }
    let result = await capture.finish(recordingStartTime: nil)
    #expect(result.frames == 1)
    #expect(result.offset == nil)
    #expect(result.failures.count == 2)
    #expect(result.failures[0].contains("sample rate changed"))
    #expect(result.failures[1].contains("WAV start offset"))
  }

  @Test(arguments: [0, -48_000, 1e12, .infinity, .nan] as [Double])
  func refusesASampleRateThatAWAVCannotHold(_ sampleRate: Double) async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let wavPath = dir.appendingPathComponent("rate.wav").path

    let capture = DeviceAudioWAVCapture(outputPath: wavPath, logger: logger)
    capture.beginRecording()
    capture.queue.sync {
      capture.appendInterleavedFloat32(samples: [0.1, 0.2], channels: 2, sampleRate: sampleRate)
    }
    let result = await capture.finish(recordingStartTime: nil)

    #expect(result.frames == 0)
    #expect(result.wavPath == nil)
    #expect(result.failures.count == 1)
    #expect(result.failures.first?.contains("sample rate") == true)
  }

  private struct DefaultRecordingCommands: VideoRecordingCommands {
    enum Error: Swift.Error { case fallbackCalled }

    func start(toFile filePath: String) async throws -> any VideoRecording {
      throw Error.fallbackCalled
    }
  }

  @Test
  func defaultRecordingCommandsRejectWAVPathWithoutAudio() async {
    let commands = DefaultRecordingCommands()
    await #expect(throws: VideoRecordingAudioError.self) {
      _ = try await commands.start(toFile: "/tmp/video.mp4", recordAudio: false, audioOutputPath: "/tmp/audio.wav")
    }
  }

  @Test
  func writerRejectsWAVPathWithoutAudioBeforeAddingOutputs() {
    let session = AVCaptureSession()
    #expect(throws: (any Error).self) {
      _ = try VideoFileWriter(
        session: session, filePath: "/tmp/video.mp4", audioOutputPath: "/tmp/audio.wav", logger: logger)
    }
    #expect(session.outputs.isEmpty)
  }

  @Test
  func audioSetupFailureLeavesTheSessionWithoutOutputs() {
    let session = AVCaptureSession()
    do {
      _ = try VideoFileWriter(session: session, filePath: "/dev/null", recordAudio: true, logger: logger)
      Issue.record("A session without audio must be refused")
    } catch {
      #expect(error.localizedDescription.contains("no audio connection"))
    }
    #expect(session.outputs.isEmpty)
  }

  @Test
  func recognizesSuccessFlaggedAVFoundationRecordingErrors() {
    let ok = NSError(
      domain: AVFoundationErrorDomain,
      code: 0,
      userInfo: [AVErrorRecordingSuccessfullyFinishedKey: true])
    let diskFull = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.diskFull.rawValue)
    #expect(VideoFileWriter.recordingFinishedSuccessfully(ok))
    #expect(!VideoFileWriter.recordingFinishedSuccessfully(diskFull))
  }
}
