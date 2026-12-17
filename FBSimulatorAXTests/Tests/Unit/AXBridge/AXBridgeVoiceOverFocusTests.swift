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
private actor CannedAnswerTransportDouble: AXBridgeTransport {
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

@objc private final class VoiceOverGuestDevice: NSObject {
  @objc let UDID = NSUUID()
  @objc var deviceType: NSObject? { nil }
}

@Suite
struct AXBridgeVoiceOverFocusTests {
  private func reader(answering answer: Data) -> (AXBridgeUIAutomation, CannedAnswerTransportDouble) {
    let transport = CannedAnswerTransportDouble(answer: answer)
    let reader = AXBridgeUIAutomation(
      simulator: SimulatorTestSupport.testableSimulator(withDevice: VoiceOverGuestDevice()), transport: transport, persistence: .exclusive)
    return (reader, transport)
  }

  @Test
  func theCursorElementIsAskedOfTheGuestAndSerializedAsOneElement() async throws {
    let (reader, transport) = reader(
      answering: try hitAnswer(
        [AXWire.Node.label.rawValue: "General", AXWire.Node.identifier.rawValue: "com.apple.settings.general"], pid: 20408))

    let response = try #require(try await reader.voiceOverFocus(options: AccessibilityRequestOptions()))
    guard case let .single(element) = response.elements else {
      Issue.record("expected one element, got \(response.elements)")
      return
    }
    #expect(element.label == "General")
    #expect(element.identifier == "com.apple.settings.general")
    #expect(response.target == .voiceOverFocus)
    let requests = await transport.requests
    guard case .voiceOverFocus = try #require(requests.first) else {
      Issue.record("expected a voiceover-focus request, got \(requests)")
      return
    }
  }

  @Test
  func noCursorElementIsNil() async throws {
    let (reader, _) = reader(answering: try emptyHitAnswer())
    #expect(try await reader.voiceOverFocus(options: AccessibilityRequestOptions()) == nil)
  }

  @Test
  func theGuestsFailureIsRaised() async throws {
    let (reader, _) = reader(answering: try failureAnswer("VoiceOver is off", kind: "runtime_failed"))
    await #expect {
      _ = try await reader.voiceOverFocus(options: AccessibilityRequestOptions())
    } throws: { error in
      "\(error)".contains("VoiceOver is off")
    }
  }

  @Test
  func voiceOverOffAndStartingAreTheErrorsTheSpeechReadThrows() async throws {
    let (off, _) = reader(answering: try failureAnswer("VoiceOver is off", kind: "voiceover_off"))
    await #expect {
      _ = try await off.voiceOverFocus(options: AccessibilityRequestOptions())
    } throws: { error in
      guard case .voiceOverOff = error as? AXBridgeError else {
        return false
      }
      return true
    }
    let (starting, _) = reader(answering: try failureAnswer("VoiceOver is on, but its process is not running yet", kind: "voiceover_not_answering"))
    await #expect {
      _ = try await starting.voiceOverFocus(options: AccessibilityRequestOptions())
    } throws: { error in
      guard case .voiceOverNotAnswering = error as? AXBridgeError else {
        return false
      }
      return "\(error)" == "VoiceOver is still starting. Try again in a few seconds."
    }
  }

  @Test
  func aNamedClientIsRejectedRatherThanIgnored() async throws {
    let (reader, transport) = reader(answering: try emptyHitAnswer())
    await #expect(throws: UIAutomationError.self) {
      _ = try await reader.voiceOverFocus(options: AccessibilityRequestOptions(clientType: .xctest))
    }
    #expect(await transport.requests.isEmpty)
  }

  @Test
  func theAccessibilityBackendDeclines() async throws {
    let automation = AccessibilityUIAutomation(simulator: SimulatorTestSupport.testableSimulator(withDevice: VoiceOverGuestDevice()), transport: .bridge)
    await #expect(throws: UIAutomationError.self) {
      _ = try await automation.voiceOverFocus(options: AccessibilityRequestOptions())
    }
  }
}
