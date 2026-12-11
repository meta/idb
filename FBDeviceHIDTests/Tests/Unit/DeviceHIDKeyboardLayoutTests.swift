/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBDeviceHID
import FBKeyboardCore
import Foundation
import Testing

@Suite("Physical layout-derived text recipes")
struct DeviceHIDKeyboardLayoutTests {
  private static func trace(_ sequence: DeviceHIDKeySequence) throws -> [String] {
    let sender = DeviceHIDKeyboardSender()
    var calls: [String] = []
    let send: (UInt32, Bool) throws -> Void = { calls.append("\($0):\($1)") }
    for contact in sequence.contacts {
      guard case let .keyboard(keys) = contact.contact else { throw DeviceHIDError.unexpectedCompletion }
      try sender.transition(to: keys, send: send)
      for index in 0..<contact.updateCount {
        let update = try #require(contact.update(at: index))
        guard case let .keyboard(keys) = update.contact else { throw DeviceHIDError.unexpectedCompletion }
        try sender.transition(to: keys, send: send)
      }
      try sender.transition(to: [], send: send)
    }
    return calls
  }

  @Test func optionAndShiftOptionAreHeldAroundEachKeyAndReleasedInReverse() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    let sequence = try DeviceHIDKeySequence.text("æÆa", layout: "Test", map: map)
    #expect(
      try Self.trace(sequence) == [
        "226:true", "4:true", "4:false", "226:false",
        "225:true", "226:true", "4:true", "4:false", "226:false", "225:false",
        "4:true", "4:false",
      ])
  }

  @Test func NFCAndDeadKeyFollowedByOrdinaryTextProduceOneCompleteRecipe() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    let composed = try DeviceHIDKeySequence.text("êea", layout: "Test", map: map)
    let decomposed = try DeviceHIDKeySequence.text("e\u{302}ea", layout: "Test", map: map)
    let expected = ["47:true", "47:false", "8:true", "8:false", "8:true", "8:false", "4:true", "4:false"]
    #expect(try Self.trace(composed) == expected)
    #expect(try Self.trace(decomposed) == expected)
  }

  @Test func extendedUSUsesStaticKeysWithRuntimeFallback() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    let sequence = try DeviceHIDKeySequence.text("aæê", layout: "us", map: map)
    #expect(
      try Self.trace(sequence) == [
        "4:true", "4:false", "226:true", "4:true", "4:false", "226:false",
        "47:true", "47:false", "8:true", "8:false",
      ])
  }

  @Test func fullTextReplayRejectsAMismatchedStaticUSCharacterBeforeInput() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("bæ", layout: "US", map: map) }
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("a🙂", layout: "Test", map: map) }
  }

  @Test func expandedModifiersAndDeadKeysRespectTheTotalEventBound() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    #expect(try Self.trace(.text(String(repeating: "æ", count: 64), layout: "Test", map: map)).count == 256)
    #expect(try Self.trace(.text(String(repeating: "ê", count: 64), layout: "Test", map: map)).count == 256)
    #expect(try Self.trace(.text(String(repeating: "Æ", count: 42), layout: "Test", map: map)).count == 252)
    for text in [String(repeating: "æ", count: 65), String(repeating: "ê", count: 65), String(repeating: "Æ", count: 43)] {
      #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text(text, layout: "Test", map: map) }
    }
  }

  @Test func LFAndTabUseNormalReturnAndTabUsages() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    #expect(try Self.trace(.text("a\n\t", layout: "Test", map: map)) == ["4:true", "4:false", "40:true", "40:false", "43:true", "43:false"])
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("a\r\n", layout: "Test", map: map) }
  }
}
