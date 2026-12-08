/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
@testable import FBSimulatorAX
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing

/// Answers with one canned read, recording the options it was asked with.
// SAFETY: each test makes one call at a time and reads the recording after it returns.
// patternlint-disable-next-line unchecked-sendable
private final class CannedVoiceOverFocusReader: AccessibilityVoiceOverFocusReading, @unchecked Sendable {
  private(set) var options: AccessibilityRequestOptions?
  private let response: AccessibilityElementsResponse

  init(_ response: AccessibilityElementsResponse) {
    self.response = response
  }

  func accessibilityVoiceOverFocus(options: AccessibilityRequestOptions) async throws -> AccessibilityElementsResponse {
    self.options = options
    return response
  }
}

@Suite
struct AccessibilityVoiceOverFocusMethodHandlerTests {
  private static func element(label: String) -> AccessibilityElementsResponse {
    var element = AccessibilityDocumentElement()
    element.label = .some(label)
    return AccessibilityElementsResponse(elements: .single(element)).withProvenance(target: .voiceOverFocus)
  }

  @Test
  func theLegacyFormatIsThePointReadsElementObject() async throws {
    let reader = CannedVoiceOverFocusReader(Self.element(label: "General"))
    let response = try await AccessibilityVoiceOverFocusMethodHandler.respond(to: .with { $0.keys = ["AXLabel"] }, using: reader)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(response.json.utf8)) as? [String: Any])
    #expect(object["AXLabel"] as? String == "General")
    #expect(reader.options?.keys == [.label])
  }

  @Test
  func noCursorElementIsNull() async throws {
    let reader = CannedVoiceOverFocusReader(AccessibilityElementsResponse(elements: .empty))
    let response = try await AccessibilityVoiceOverFocusMethodHandler.respond(to: Idb_AccessibilityVoiceOverFocusRequest(), using: reader)
    #expect(response.json == "null")
    #expect(reader.options?.keys == AXKeys.defaultSet)
  }

  @Test
  func theCompleteFormatNamesTheTarget() async throws {
    let reader = CannedVoiceOverFocusReader(Self.element(label: "General"))
    let response = try await AccessibilityVoiceOverFocusMethodHandler.respond(to: .with { $0.format = .complete }, using: reader)
    let document = try #require(try JSONSerialization.jsonObject(with: Data(response.json.utf8)) as? [String: Any])
    let target = try #require(document["target"] as? [String: Any])
    #expect(target["kind"] as? String == "voiceover_focus")
  }

  @Test
  func keysNoneOfWhichAreKnownAreRefused() async throws {
    let reader = CannedVoiceOverFocusReader(Self.element(label: "General"))
    await #expect(throws: RPCError.self) {
      _ = try await AccessibilityVoiceOverFocusMethodHandler.respond(to: .with { $0.keys = ["not-a-key"] }, using: reader)
    }
    #expect(reader.options == nil)
  }
}
