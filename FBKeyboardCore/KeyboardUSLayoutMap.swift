/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

/// The US ANSI keyboard layout for characters with a single unmodified or shifted key.
public enum KeyboardUSLayoutMap {

  public static func stroke(for character: Character) -> KeyboardStroke? {
    if let ascii = character.asciiValue {
      switch ascii {
      case 0x61...0x7A: return KeyboardStroke(usage: UInt32(ascii - 0x61) + 0x04) // a-z
      case 0x41...0x5A: return KeyboardStroke(usage: UInt32(ascii - 0x41) + 0x04, modifiers: .shift) // A-Z
      case 0x31...0x39: return KeyboardStroke(usage: UInt32(ascii - 0x31) + 0x1E) // 1-9
      default: break
      }
    }
    if let usage = unshifted[character] {
      return KeyboardStroke(usage: usage)
    }
    if let usage = shifted[character] {
      return KeyboardStroke(usage: usage, modifiers: .shift)
    }
    return nil
  }

  private static let unshifted: [Character: UInt32] = [
    "0": 0x27, "\n": 0x28, "\t": 0x2B, " ": 0x2C, "-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30,
    "\\": 0x31, ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38,
  ]

  private static let shifted: [Character: UInt32] = [
    "!": 0x1E, "@": 0x1F, "#": 0x20, "$": 0x21, "%": 0x22, "^": 0x23, "&": 0x24, "*": 0x25,
    "(": 0x26, ")": 0x27, "_": 0x2D, "+": 0x2E, "{": 0x2F, "}": 0x30, "|": 0x31, ":": 0x33,
    "\"": 0x34, "~": 0x35, "<": 0x36, ">": 0x37, "?": 0x38,
  ]
}
