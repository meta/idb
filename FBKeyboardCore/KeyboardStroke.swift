/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

/// The modifier keys held while a key is pressed.
public struct KeyboardModifiers: OptionSet, Hashable, Sendable {
  public let rawValue: UInt8

  public init(rawValue: UInt8) {
    self.rawValue = rawValue
  }

  /// Left shift.
  public static let shift = KeyboardModifiers(rawValue: 1 << 0)
  /// Left option.
  public static let option = KeyboardModifiers(rawValue: 1 << 1)

  /// The USB HID usages (page 0x07) of the held modifiers, in the order they are pressed.
  public var usages: [UInt32] {
    var usages: [UInt32] = []
    if contains(.shift) { usages.append(0xE1) }
    if contains(.option) { usages.append(0xE2) }
    return usages
  }
}

/// One key press: a USB HID keyboard usage (page 0x07) and the modifiers held around it.
public struct KeyboardStroke: Equatable, Hashable, Sendable {
  public let usage: UInt32
  public let modifiers: KeyboardModifiers

  public init(usage: UInt32, modifiers: KeyboardModifiers = []) {
    self.usage = usage
    self.modifiers = modifiers
  }
}
