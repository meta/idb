/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBKeyboardCore
import Testing

@Suite
struct KeyboardUSLayoutMapTests {
  @Test
  func lettersAndDigitsUseTheirPositionsAndShiftLayer() {
    for (base, firstUsage) in [(UInt8(0x61), UInt32(0x04)), (UInt8(0x31), UInt32(0x1E))] {
      let count = base == 0x61 ? 26 : 9
      for index in 0..<count {
        let character = Character(UnicodeScalar(base + UInt8(index)))
        #expect(KeyboardUSLayoutMap.stroke(for: character) == KeyboardStroke(usage: firstUsage + UInt32(index)))
        if base == 0x61 {
          let uppercase = Character(UnicodeScalar(base + UInt8(index) - 0x20))
          #expect(KeyboardUSLayoutMap.stroke(for: uppercase) == KeyboardStroke(usage: firstUsage + UInt32(index), modifiers: .shift))
        }
      }
    }
  }

  @Test
  func punctuationAndWhitespaceUseTheUSKeys() {
    let pairs: [(Character, Character, UInt32)] = [
      ("1", "!", 0x1E), ("2", "@", 0x1F), ("3", "#", 0x20), ("4", "$", 0x21), ("5", "%", 0x22),
      ("6", "^", 0x23), ("7", "&", 0x24), ("8", "*", 0x25), ("9", "(", 0x26), ("0", ")", 0x27),
      ("-", "_", 0x2D), ("=", "+", 0x2E), ("[", "{", 0x2F), ("]", "}", 0x30), ("\\", "|", 0x31),
      (";", ":", 0x33), ("'", "\"", 0x34), ("`", "~", 0x35), (",", "<", 0x36), (".", ">", 0x37), ("/", "?", 0x38),
    ]
    for (plain, shifted, usage) in pairs {
      #expect(KeyboardUSLayoutMap.stroke(for: plain) == KeyboardStroke(usage: usage))
      #expect(KeyboardUSLayoutMap.stroke(for: shifted) == KeyboardStroke(usage: usage, modifiers: .shift))
    }
    let whitespace: [(Character, UInt32)] = [("\n", 0x28), ("\t", 0x2B), (" ", 0x2C)]
    for (character, usage) in whitespace {
      #expect(KeyboardUSLayoutMap.stroke(for: character) == KeyboardStroke(usage: usage))
    }
  }

  @Test
  func unsupportedCharactersDoNotGainAFallback() {
    for character: Character in ["ß", "é", "€", "\r", "\r\n", "😀"] {
      #expect(KeyboardUSLayoutMap.stroke(for: character) == nil)
    }
  }

  @Test
  func modifierUsagesAreInPressOrderAndIgnoreUnknownBits() {
    #expect(KeyboardModifiers(rawValue: 0).usages.isEmpty)
    #expect(KeyboardModifiers.shift.usages == [0xE1])
    #expect(KeyboardModifiers.option.usages == [0xE2])
    #expect(KeyboardModifiers([.option, .shift]).usages == [0xE1, 0xE2])
    #expect(KeyboardModifiers(rawValue: 0xFF).usages == [0xE1, 0xE2])
  }
}
