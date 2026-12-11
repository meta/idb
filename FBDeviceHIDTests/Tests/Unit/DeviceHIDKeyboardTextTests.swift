/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBDeviceHID
import Testing

@Suite("Physical US keyboard translation")
struct DeviceHIDKeyboardTextTests {
  private static let keyMap: [(Character, UInt32, Bool)] = [
    ("a", 4, false), ("b", 5, false), ("c", 6, false), ("d", 7, false), ("e", 8, false),
    ("f", 9, false), ("g", 10, false), ("h", 11, false), ("i", 12, false), ("j", 13, false),
    ("k", 14, false), ("l", 15, false), ("m", 16, false), ("n", 17, false), ("o", 18, false),
    ("p", 19, false), ("q", 20, false), ("r", 21, false), ("s", 22, false), ("t", 23, false),
    ("u", 24, false), ("v", 25, false), ("w", 26, false), ("x", 27, false), ("y", 28, false),
    ("z", 29, false), ("A", 4, true), ("B", 5, true), ("C", 6, true), ("D", 7, true),
    ("E", 8, true), ("F", 9, true), ("G", 10, true), ("H", 11, true), ("I", 12, true),
    ("J", 13, true), ("K", 14, true), ("L", 15, true), ("M", 16, true), ("N", 17, true),
    ("O", 18, true), ("P", 19, true), ("Q", 20, true), ("R", 21, true), ("S", 22, true),
    ("T", 23, true), ("U", 24, true), ("V", 25, true), ("W", 26, true), ("X", 27, true),
    ("Y", 28, true), ("Z", 29, true), ("1", 30, false), ("2", 31, false), ("3", 32, false),
    ("4", 33, false), ("5", 34, false), ("6", 35, false), ("7", 36, false), ("8", 37, false),
    ("9", 38, false), ("0", 39, false), ("\n", 40, false), ("\t", 43, false), (";", 51, false),
    ("=", 46, false), (",", 54, false), ("-", 45, false), (".", 55, false), ("/", 56, false),
    ("`", 53, false), ("[", 47, false), ("\\", 49, false), ("]", 48, false), ("'", 52, false),
    (" ", 44, false), ("!", 30, true), ("@", 31, true), ("#", 32, true), ("$", 33, true),
    ("%", 34, true), ("^", 35, true), ("&", 36, true), ("*", 37, true), ("(", 38, true),
    (")", 39, true), ("_", 45, true), ("+", 46, true), ("{", 47, true), ("}", 48, true),
    (":", 51, true), ("\"", 52, true), ("|", 49, true), ("<", 54, true), (">", 55, true),
    ("?", 56, true), ("~", 53, true),
  ]

  @Test func everyCharacterPreservesCompleteDownUpOrdering() throws {
    let characters = (UInt8(0x20)...UInt8(0x7E)).map { Character(UnicodeScalar($0)) } + ["\t", "\n"]
    for character in characters {
      let entries = Self.keyMap.filter { $0.0 == character }
      try #require(entries.count == 1, "\(character.debugDescription)")
      let (_, usage, shifted) = try #require(entries.first)
      let sequence = try DeviceHIDKeySequence.text(String(character), layout: "US")
      let sender = DeviceHIDKeyboardSender()
      var trace: [String] = []
      let send: (UInt32, Bool) throws -> Void = { trace.append("\($0):\($1)") }
      for contact in sequence.contacts {
        try sender.transition(to: Self.keys(contact.contact), send: send)
        for index in 0..<contact.updateCount {
          let update = try #require(contact.update(at: index))
          try sender.transition(to: Self.keys(update.contact), send: send)
        }
        try sender.transition(to: [], send: send)
      }
      let expected =
        shifted
        ? ["225:true", "\(usage):true", "\(usage):false", "225:false"]
        : ["\(usage):true", "\(usage):false"]
      #expect(trace == expected, "\(character.debugDescription)")
    }
  }

  private static func keys(_ contact: DeviceHIDContact) throws -> [UInt32] {
    let keys: [UInt32]?
    if case let .keyboard(pressed) = contact { keys = pressed } else { keys = nil }
    return try #require(keys)
  }

  @Test(arguments: ["\r", "\r\n", "\u{0000}", "\u{0008}", "\u{001B}", "\u{007F}"])
  func otherASCIIControlsRejectBeforeTranslation(_ text: String) {
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text(text, layout: "US") }
  }

  @Test func textBoundsCountExpandedKeyEvents() throws {
    #expect(try DeviceHIDKeySequence.text(String(repeating: "a", count: 128), layout: "US").contacts.count == 128)
    #expect(try DeviceHIDKeySequence.text(String(repeating: "A", count: 64), layout: "US").contacts.count == 64)
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text(String(repeating: "a", count: 129), layout: "US") }
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text(String(repeating: "A", count: 65), layout: "US") }
  }
}
