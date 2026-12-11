/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBKeyboardCore
import Foundation
import Testing

/// Validation of keyboard layout data, without a simulator runtime.
@Suite
struct KeyboardLayoutMapTests {

  @Test
  func theLowestUsageAndFewestModifiersTypeDirectCharacters() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    #expect(map.keystrokes(for: "a") == [KeyboardStroke(usage: 0x04)])
    #expect(map.keystrokes(for: "A") == [KeyboardStroke(usage: 0x04, modifiers: .shift)])
    #expect(map.keystrokes(for: "æ") == [KeyboardStroke(usage: 0x04, modifiers: .option)])
    #expect(map.keystrokes(for: "Æ") == [KeyboardStroke(usage: 0x04, modifiers: [.shift, .option])])
    #expect(map.keystrokes(for: "e") == [KeyboardStroke(usage: 0x08)])
    #expect(map.keystrokes(for: "😀") == nil)
  }

  @Test
  func aDeadKeyComposesWithALetterOrSpaceWithoutChangingTheNextCharacter() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    let dead = KeyboardStroke(usage: 0x2F)
    let letter = KeyboardStroke(usage: 0x08)
    let space = KeyboardStroke(usage: 0x2C)
    #expect(map.keystrokes(for: "ê") == [dead, letter])
    #expect(map.keystrokes(for: "^") == [dead, space])
    #expect(map.text(typedBy: [dead, letter, letter]) == "êe")
    #expect(map.text(typedBy: [dead, space, letter]) == "^e")
    #expect(map.text(typedBy: [dead]).isEmpty)
    #expect(map.text(typedBy: [letter]) == "e")
  }

  @Test
  func returnAndTabAreMappedAndReturnIsReplayedAsALineFeed() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    #expect(map.keystrokes(for: "\n") == [KeyboardStroke(usage: 0x28)])
    #expect(map.keystrokes(for: "\t") == [KeyboardStroke(usage: 0x2B)])
    #expect(map.text(typedBy: [KeyboardStroke(usage: 0x04), KeyboardStroke(usage: 0x28), KeyboardStroke(usage: 0x2B)]) == "a\n\t")
    #expect(map.text(typedBy: []).isEmpty)
  }

  @Test
  func aCharacterOfSeveralScalarsMapsOnlyWhenEveryScalarHasAKey() throws {
    let map = try #require(KeyboardLayoutMap(uchr: KeyboardLayoutFixture.data()))
    let strokes = [KeyboardStroke(usage: 0x0A), KeyboardStroke(usage: 0x0B)]
    #expect(map.keystrokes(for: "कि") == strokes)
    #expect(map.text(typedBy: strokes) == "कि")
    #expect(map.keystrokes(for: "क\u{94D}") == nil)
  }

  @Test
  func truncatedTablesAndStateRecordsAreNotRead() {
    let data = KeyboardLayoutFixture.data()
    for count in [12, 40, data.count / 2, data.count - 1] {
      #expect(KeyboardLayoutMap(uchr: data.prefix(count)) == nil)
    }
  }

  @Test
  func dataThatIsNotALayoutIsNotRead() {
    #expect(KeyboardLayoutMap(uchr: Data()) == nil)
    #expect(KeyboardLayoutMap(uchr: Data(repeating: 0, count: 4096)) == nil)
    #expect(KeyboardLayoutMap(uchr: Data("<?xml version=\"1.0\"?>".utf8) + Data(repeating: 0x20, count: 64)) == nil)
  }

  @Test
  func aLayoutHeaderWhoseTablesLieOutsideTheDataIsNotRead() {
    // The header of a layout with one keyboard type, whose tables would all be past the end.
    var header = Data([0x02, 0x10, 0x00, 0x01, 0, 0, 0, 0, 1, 0, 0, 0])
    for field: UInt32 in [0, 0, 0x1000, 0x2000, 0, 0, 0] {
      header += withUnsafeBytes(of: field.littleEndian) { Data($0) }
    }
    #expect(KeyboardLayoutMap(uchr: header) == nil)
    #expect(KeyboardLayoutMap(uchr: header + Data(repeating: 0, count: 64)) == nil)
  }
}
