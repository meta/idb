/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorAX
import FBSimulatorControl
import FBSimulatorServices
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf

struct SettingMethodHandler {

  let target: CompanionTarget

  func handle(request: Idb_SettingRequest, context: ServerContext) async throws -> Idb_SettingResponse {
    switch request.setting {
    case let .hardwareKeyboard(hardwareKeyboard):
      try await target.simulator().preferences.apply(.hardwareKeyboard(hardwareKeyboard.enabled))

    case let .stringSetting(stringSetting):
      switch stringSetting.setting {
      case .locale:
        try await target.simulator().preferences.apply(.locale(localeIdentifier: stringSetting.value))

      case .any:
        let domain = stringSetting.domain.isEmpty ? nil : stringSetting.domain
        let type = stringSetting.valueType.isEmpty ? nil : stringSetting.valueType
        let resolution = try SimulatorSettingResolution(name: stringSetting.name, value: stringSetting.value, type: type, domain: domain)
        let simulator = try target.simulator()
        try await Self.apply(resolution, to: simulator)

      case .UNRECOGNIZED:
        throw RPCError(code: .invalidArgument, message: "Unknown setting case")
      }
    case .none:
      throw RPCError(code: .invalidArgument, message: "Unknown setting case")
    }

    return .init()
  }

  /// Applies `resolution`. Turning VoiceOver on first starts reading VoiceOver's full output in the background, so
  /// that `ui voiceover-speech` has the full text of what VoiceOver speaks from the start; turning it off stops that.
  static func apply(_ resolution: SimulatorSettingResolution, to simulator: Simulator) async throws {
    guard let voiceOverEnabled = voiceOverChange(resolution) else {
      try await simulator.preferences.apply(resolution)
      return
    }
    // A failed enable stops only a stream started for a VoiceOver that was off; one reading for VoiceOver already on
    // stays, as VoiceOver does.
    let startedForThisChange = voiceOverEnabled && simulator.startReadingVoiceOverSpeech()
    do {
      try await simulator.preferences.apply(resolution)
    } catch {
      if startedForThisChange {
        simulator.stopReadingVoiceOverSpeech()
      }
      throw error
    }
    if !voiceOverEnabled {
      simulator.stopReadingVoiceOverSpeech()
    }
  }

  /// Whether `resolution` turns VoiceOver on or off, or nil when it is another setting.
  static func voiceOverChange(_ resolution: SimulatorSettingResolution) -> Bool? {
    guard case let .setting(.voiceOver(enabled)) = resolution else {
      return nil
    }
    return enabled
  }
}

struct GetSettingMethodHandler {

  let target: CompanionTarget

  func handle(request: Idb_GetSettingRequest, context: ServerContext) async throws -> Idb_GetSettingResponse {
    switch request.setting {
    case .locale:
      let localeIdentifier = try await target.simulator().preferences.currentPreference("AppleLocale", domain: nil)
      return .with {
        $0.value = localeIdentifier
      }
    case .any:
      let domain = request.domain.isEmpty ? nil : request.domain
      let value = try await target.simulator().preferences.currentSettingValue(name: request.name, domain: domain)
      return .with {
        $0.value = value
      }
    case .UNRECOGNIZED:
      throw RPCError(code: .invalidArgument, message: "Unknown setting case")
    }
  }
}

struct ListSettingsMethodHandler {

  func handle(request: Idb_ListSettingRequest, context: ServerContext) async throws -> Idb_ListSettingResponse {
    switch request.setting {
    case .locale:
      return .with {
        $0.values = NSLocale.availableLocaleIdentifiers
      }
    case .any, .UNRECOGNIZED:
      throw RPCError(code: .invalidArgument, message: "Unknown setting case")
    }
  }
}
