/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBSimulatorAX
import FBSimulatorBridgeProtocol
@testable import FBSimulatorControl
import Foundation
import Testing

/// Answers every request with one canned guest answer, recording what was asked.
private actor SpeechAnswerTransportDouble: AXBridgeTransport {
  private let answer: Data
  private(set) var requests: [AXBridgeRequest] = []

  init(answer: Data) {
    self.answer = answer
  }

  func send(_ request: AXBridgeRequest) async throws -> AXBridgeReply {
    requests.append(request)
    return try AXBridgeReply(answer: answer, for: request)
  }

  func send(_ request: AXBridgeRequest, receiveTimeout: TimeInterval) async throws -> AXBridgeReply {
    try await send(request)
  }
}

@objc private final class VoiceOverSpeechGuestDevice: NSObject {
  @objc let UDID = NSUUID()
  @objc var deviceType: NSObject? { nil }
}

@Suite
struct AXBridgeVoiceOverSpeechTests {
  private func reader(answering answer: Data) -> (AXBridgeUIAutomation, SpeechAnswerTransportDouble) {
    let transport = SpeechAnswerTransportDouble(answer: answer)
    let reader = AXBridgeUIAutomation(
      simulator: SimulatorTestSupport.testableSimulator(withDevice: VoiceOverSpeechGuestDevice()), transport: transport, persistence: .exclusive)
    return (reader, transport)
  }

  private let longHint = "Volume 50 percent adjustable Swipe up or down with one finger to"

  @Test
  func theRecordIsAskedOfTheGuestAndKeptNewestFirst() async throws {
    let (reader, transport) = reader(
      answering: try answerData(
        .speech(BridgeAXSpeechResponse(entries: [.init(text: longHint), .init(text: "Save Button")]))))

    let entries = try await reader.voiceOverSpeech()
    #expect(entries.map(\.text) == [longHint, "Save Button"])
    #expect(entries.map(\.mayBeCut) == [true, false])
    let requests = await transport.requests
    #expect(requests == [.voiceOverSpeech])
  }

  @Test
  func anEmptyRecordIsNoEntries() async throws {
    let (reader, _) = reader(answering: try answerData(.speech(BridgeAXSpeechResponse(entries: []))))
    #expect(try await reader.voiceOverSpeech().isEmpty)
  }

  @Test
  func theGuestsFailureIsRaised() async throws {
    let (reader, _) = reader(answering: try failureAnswer("AXVoiceOverServer is unavailable", kind: "runtime_failed"))
    await #expect {
      _ = try await reader.voiceOverSpeech()
    } throws: { error in
      guard case let .guestFailure(message) = error as? AXBridgeError else {
        return false
      }
      return message == "AXVoiceOverServer is unavailable"
    }
  }

  @Test
  func voiceOverBeingOffIsItsOwnError() async throws {
    let (reader, _) = reader(answering: try failureAnswer("VoiceOver is off", kind: "voiceover_off"))
    await #expect {
      _ = try await reader.voiceOverSpeech()
    } throws: { error in
      guard case .voiceOverOff = error as? AXBridgeError else {
        return false
      }
      return true
    }
  }

  @Test
  func voiceOverNotAnsweringIsItsOwnError() async throws {
    let (reader, _) = reader(answering: try failureAnswer("VoiceOver did not answer within 4 s; it may still be starting", kind: "voiceover_not_answering"))
    await #expect {
      _ = try await reader.voiceOverSpeech()
    } throws: { error in
      guard case let .voiceOverNotAnswering(message) = error as? AXBridgeError else {
        return false
      }
      return message == "VoiceOver did not answer within 4 s; it may still be starting"
    }
  }

  @Test
  func theAccessibilityBackendDeclines() async throws {
    let automation = AccessibilityUIAutomation(
      simulator: SimulatorTestSupport.testableSimulator(withDevice: VoiceOverSpeechGuestDevice()), transport: .bridge)
    await #expect(throws: UIAutomationError.self) {
      _ = try await automation.voiceOverSpeech()
    }
  }
}

@Suite
struct VoiceOverSpokenEntryTests {
  @Test
  func aTextAsLongAsVoiceOverRecordsMayBeCut() {
    let text = String(repeating: "a", count: VoiceOverSpokenEntry.recordedTextLimit)
    #expect(VoiceOverSpokenEntry(text: text).mayBeCut)
    #expect(!VoiceOverSpokenEntry(text: String(text.dropLast())).mayBeCut)
  }

  @Test
  func theLimitCountsUTF16CodeUnitsAsVoiceOverDoes() {
    // 32 characters, each two UTF-16 code units: as long as VoiceOver records.
    let text = String(repeating: "\u{1F600}", count: VoiceOverSpokenEntry.recordedTextLimit / 2)
    #expect(VoiceOverSpokenEntry(text: text).mayBeCut)
  }
}
