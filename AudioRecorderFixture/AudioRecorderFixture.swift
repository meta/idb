/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import Darwin
import Foundation

/// What the recorder reported when it stopped.
private final class RecordingObserver: NSObject, AVAudioRecorderDelegate {
  private(set) var finishedSuccessfully: Bool?
  private(set) var encodeError: String?

  func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
    finishedSuccessfully = flag
  }

  func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
    encodeError = error.map { String(describing: $0) } ?? "an unspecified encode error"
  }
}

@main
private enum AudioRecorderFixture {
  private struct Outcome: Encodable {
    let exitCode: Int32
    let audioInjection: String
  }

  static func main() {
    let result = run()
    if CommandLine.arguments.count == 4 {
      let resultURL = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathExtension("result")
      let outcome = Outcome(
        exitCode: result,
        audioInjection: ProcessInfo.processInfo.environment["IDB_AUDIO_INJECTION"] ?? "")
      do {
        try JSONEncoder().encode(outcome).write(to: resultURL, options: .atomic)
      } catch {
        NSLog("Failed to write recorder outcome: %@", String(describing: error))
        exit(1)
      }
    }
    exit(result)
  }

  private static func run() -> Int32 {
    let arguments = CommandLine.arguments
    guard arguments.count == 4 else {
      NSLog("Usage: %@ <capture.wav> <ready-marker> <duration-seconds>", arguments[0])
      return 64
    }
    let captureURL = URL(fileURLWithPath: arguments[1])
    let readyURL = URL(fileURLWithPath: arguments[2])
    guard let duration = TimeInterval(arguments[3]), duration > 0 else {
      NSLog("Recording duration must be positive")
      return 64
    }

    let session = AVAudioSession.sharedInstance()
    guard AVAudioApplication.shared.recordPermission == .granted else {
      NSLog(
        "The microphone was not permitted to %@",
        Bundle.main.bundleIdentifier ?? "this process")
      return 1
    }

    do {
      try session.setCategory(.record, mode: .default)
      try session.setPreferredSampleRate(48_000)
      try session.setActive(true)
    } catch {
      NSLog("Failed to configure the recording session: %@", String(describing: error))
      return 1
    }
    guard session.isInputAvailable else {
      NSLog("No audio input is available on this simulator's host, so nothing can be recorded")
      return 1
    }

    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 48_000,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
    ]
    let recorder: AVAudioRecorder
    do {
      recorder = try AVAudioRecorder(url: captureURL, settings: settings)
    } catch {
      NSLog("Failed to create recorder: %@", String(describing: error))
      return 1
    }

    let observer = RecordingObserver()
    recorder.delegate = observer
    guard recorder.record(forDuration: duration) else {
      NSLog("No usable audio input is available on this simulator's host")
      return 1
    }
    do {
      try Data("ready".utf8).write(to: readyURL, options: .atomic)
    } catch {
      NSLog("Failed to write ready marker: %@", String(describing: error))
      return 1
    }

    let started = Date()
    let deadline = Date(timeIntervalSinceNow: duration + 10)
    while observer.finishedSuccessfully == nil, observer.encodeError == nil, deadline.timeIntervalSinceNow > 0 {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    let recorded = Date().timeIntervalSince(started)
    if let encodeError = observer.encodeError {
      recorder.stop()
      NSLog("The recording failed to encode: %@", encodeError)
      return 1
    }
    guard let finishedSuccessfully = observer.finishedSuccessfully else {
      recorder.stop()
      NSLog("The recording did not end within %.1fs of its %.1fs duration", recorded - duration, duration)
      return 1
    }
    guard finishedSuccessfully else {
      NSLog("The recorder reported that the recording did not finish successfully")
      return 1
    }
    // An interruption also ends a recording, and leaves a short capture.
    guard recorded >= duration - 0.5 else {
      NSLog("The recording stopped after %.1fs of %.1fs", recorded, duration)
      return 1
    }
    return 0
  }
}
