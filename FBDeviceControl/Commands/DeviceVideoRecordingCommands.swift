/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import FBControlCore
import FBVideoCore
import Foundation
import os

private enum DeviceVideoRecordingCommandError: Error {
  case missingDevice
  case recordingAlreadyActive
  case missingVideo(deviceDescription: String)
}

extension DeviceVideoRecordingCommandError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .missingDevice:
      return "Device is nil"
    case .recordingAlreadyActive:
      return "Cannot create a new video recording session, one is already active"
    case .missingVideo(let deviceDescription):
      return "There was no existing video instance for \(deviceDescription)"
    }
  }
}

public final class DeviceVideoRecordingCommands: VideoRecordingCommands {
  private weak let device: Device?
  private var video: DeviceVideo?

  public init(device: Device) {
    self.device = device
  }

  public var capturesEmbeddedAudio: Bool { true }

  // MARK: - Async

  public func start(toFile filePath: String) async throws -> any VideoRecording {
    try await start(toFile: filePath, recordAudio: false, audioOutputPath: nil)
  }

  public func start(toFile filePath: String, recordAudio: Bool, audioOutputPath: String?) async throws -> any VideoRecording {
    guard let device else {
      throw DeviceVideoRecordingCommandError.missingDevice
    }
    if video != nil {
      throw DeviceVideoRecordingCommandError.recordingAlreadyActive
    }
    let video = try await DeviceVideo(
      device: device, filePath: filePath, recordAudio: recordAudio, audioOutputPath: audioOutputPath)
    self.video = video
    do {
      try await video.startRecording()
    } catch {
      self.video = nil
      throw error
    }
    return DeviceVideoRecording(commands: self)
  }

  fileprivate func stop() async throws -> (url: URL, audio: EmbeddedRecordedAudio?) {
    guard let device else {
      throw DeviceVideoRecordingCommandError.missingDevice
    }
    guard let video else {
      throw DeviceVideoRecordingCommandError.missingVideo(deviceDescription: "\(device)")
    }
    self.video = nil
    let url = try await video.stop()
    return (url, video.embeddedAudio)
  }
}

private final class DeviceVideoRecording: VideoRecording {
  private let commands: DeviceVideoRecordingCommands
  private let audio = OSAllocatedUnfairLock<EmbeddedRecordedAudio?>(initialState: nil)

  init(commands: DeviceVideoRecordingCommands) {
    self.commands = commands
  }

  var embeddedAudio: EmbeddedRecordedAudio? {
    audio.withLock { $0 }
  }

  func stop() async throws -> URL {
    let result = try await commands.stop()
    audio.withLock { $0 = result.audio }
    return result.url
  }
}
