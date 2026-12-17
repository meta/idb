/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBSimulatorAX
import FBSimulatorControl
import FBSimulatorServices
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing

/// Answers with one canned read, recording the limit it was asked for.
private actor CannedVoiceOverSpeechReader: AccessibilityVoiceOverSpeechReading {
  let speech: VoiceOverSpeech
  private(set) var limits: [Int] = []

  init(_ speech: VoiceOverSpeech) {
    self.speech = speech
  }

  func accessibilityVoiceOverSpeech(limit: Int) async throws -> VoiceOverSpeech {
    limits.append(limit)
    return speech
  }
}

private struct FailingReader: AccessibilityVoiceOverSpeechReading {
  let error: any Error

  func accessibilityVoiceOverSpeech(limit: Int) async throws -> VoiceOverSpeech {
    throw error
  }
}

@Suite
struct AccessibilityVoiceOverSpeechMethodHandlerTests {
  private static let logged = VoiceOverSpeechEntry(
    text: "Export, Button, Exports the report as a PDF file and attaches it to a new email message",
    parts: ["Export", "Button", "Exports the report as a PDF file and attaches it to a new email message"],
    time: Date(timeIntervalSince1970: 1_796_830_238.794), truncationReason: nil)
  private static let cut = VoiceOverSpeechEntry(
    text: "Volume 50 percent adjustable Swipe up or down with one finger to", parts: [], time: nil, truncationReason: .beforeCapture)
  private static let whole = VoiceOverSpeechEntry(text: "VoiceOver on", parts: [], time: nil, truncationReason: nil)

  @Test
  func eachEntryCarriesItsTextPartsTimeAndTruncationReason() async throws {
    let reader = CannedVoiceOverSpeechReader(VoiceOverSpeech(entries: [Self.logged, Self.cut, Self.whole]))
    let response = try await AccessibilityVoiceOverSpeechMethodHandler.respond(to: .with { $0.limit = 3 }, using: reader)
    #expect(await reader.limits == [3])
    #expect(response.entries.map(\.text) == [Self.logged.text, Self.cut.text, "VoiceOver on"])
    #expect(response.entries.map(\.parts) == [Self.logged.parts, [], []])
    #expect(response.entries.map(\.timestamp) == [1_796_830_238.794, 0, 0])
    #expect(response.entries.map(\.truncationReason) == [.unspecified, .beforeCapture, .unspecified])
  }

  @Test
  func everyTruncationReasonHasItsOwnValue() async throws {
    let entries = VoiceOverTruncationReason.allCases.map { VoiceOverSpeechEntry(text: Self.cut.text, parts: [], time: nil, truncationReason: $0) }
    let response = try await AccessibilityVoiceOverSpeechMethodHandler.respond(
      to: .with { $0.limit = 5 }, using: CannedVoiceOverSpeechReader(VoiceOverSpeech(entries: entries)))
    #expect(
      response.entries.map(\.truncationReason) == [
        .beforeCapture, .notProvided, .stillArriving, .unsupportedFormat, .unavailable,
      ])
  }

  @Test
  func noLimitAsksForTheLatestEntry() async throws {
    let reader = CannedVoiceOverSpeechReader(VoiceOverSpeech(entries: [Self.logged]))
    _ = try await AccessibilityVoiceOverSpeechMethodHandler.respond(to: Idb_AccessibilityVoiceOverSpeechRequest(), using: reader)
    #expect(await reader.limits == [1])
  }

  @Test
  func anEmptyRecordAnswersNoEntries() async throws {
    let response = try await AccessibilityVoiceOverSpeechMethodHandler.respond(
      to: .with { $0.limit = 3 }, using: CannedVoiceOverSpeechReader(VoiceOverSpeech(entries: [])))
    #expect(response.entries.isEmpty)
  }

  @Test
  func aFailureIsRaisedAsItIsForErrorMappingToReport() async throws {
    // The provider maps it with `ErrorMapping`, as for every other method.
    await #expect {
      _ = try await AccessibilityVoiceOverSpeechMethodHandler.respond(
        to: Idb_AccessibilityVoiceOverSpeechRequest(), using: FailingReader(error: AXBridgeError.voiceOverOff))
    } throws: { error in
      guard case .voiceOverOff = error as? AXBridgeError else {
        return false
      }
      return true
    }
  }
}

@Suite
struct VoiceOverSettingChangeTests {
  @Test
  func turningVoiceOverOnOrOffIsAChange() throws {
    #expect(SettingMethodHandler.voiceOverChange(try SimulatorSettingResolution(name: "voiceover", value: "enable", type: nil, domain: nil)) == true)
    #expect(SettingMethodHandler.voiceOverChange(try SimulatorSettingResolution(name: "voiceover", value: "disable", type: nil, domain: nil)) == false)
  }

  @Test
  func anotherSettingIsNot() throws {
    #expect(SettingMethodHandler.voiceOverChange(try SimulatorSettingResolution(name: "reduce-motion", value: "enable", type: nil, domain: nil)) == nil)
    #expect(SettingMethodHandler.voiceOverChange(try SimulatorSettingResolution(name: "AppleLocale", value: "en_GB", type: nil, domain: nil)) == nil)
  }
}
