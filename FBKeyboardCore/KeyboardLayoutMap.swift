/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

internal import CoreServices
import Foundation

/// The key strokes that type each character of one hardware keyboard layout, inverted from the
/// layout's HID-indexed `uchr` data.
public struct KeyboardLayoutMap: Sendable {

  private let uchr: Data
  private let strokes: [Character: [KeyboardStroke]]

  /// Creates a map from trusted, HID-indexed keyboard-layout data.
  /// Returns `nil` for invalid table formats or storage bounds. This is not an untrusted-input validator.
  public init?(uchr: Data) {
    guard Self.isWellFormed(uchr) else {
      return nil
    }
    let keys = Self.keys.flatMap { key in Self.modifiers.map { KeyboardStroke(usage: key, modifiers: $0) } }
    // What every key types, and the state it leaves, with no dead key pending.
    let alone = keys.map { Self.translate($0, uchr: uchr) }
    // Whether a state left behind changes what the next key types. A state that is not zero is
    // harmless otherwise, and is what most completed compositions leave.
    var disturbing: [UInt32: Bool] = [0: false]
    func disturbs(_ state: UInt32) -> Bool {
      if let known = disturbing[state] {
        return known
      }
      let disturbs = zip(keys, alone).contains { Self.translate($0, uchr: uchr, deadKeyState: state).text != $1.text }
      disturbing[state] = disturbs
      return disturbs
    }
    var direct: [Character: KeyboardStroke] = [:]
    var deadKeys: [(key: KeyboardStroke, state: UInt32)] = []
    for (key, (text, state)) in zip(keys, alone) {
      if let character = text.first, text.count == 1 {
        if direct[character].map({ Self.cost(key) < Self.cost($0) }) ?? true, !disturbs(state) {
          direct[character] = key
        }
      } else if text.isEmpty, state != 0 {
        deadKeys.append((key, state))
      }
    }
    var composed: [Character: (dead: KeyboardStroke, key: KeyboardStroke)] = [:]
    for (dead, deadState) in deadKeys {
      // The second key is one that types a character of its own. For a key that types nothing the
      // layout data ends the dead key with its character alone, which is not what the guest types.
      for (key, typed) in zip(keys, alone) where !typed.text.isEmpty {
        // A completed composition is one character and a failed one is two. A dead key's own
        // character is composed with space.
        let (text, state) = Self.translate(key, uchr: uchr, deadKeyState: deadState)
        guard let character = text.first, text.count == 1, direct[character] == nil else { continue }
        if let current = composed[character], Self.cost(current.dead) + Self.cost(current.key) <= Self.cost(dead) + Self.cost(key) { continue }
        if !disturbs(state) {
          composed[character] = (dead, key)
        }
      }
    }
    var strokes = direct.mapValues { [$0] }
    for (character, sequence) in composed {
      strokes[character] = [sequence.dead, sequence.key]
    }
    // Return types a carriage return in every layout; a line feed is what text carries.
    strokes["\n"] = [KeyboardStroke(usage: Self.returnKey)]
    strokes["\t"] = [KeyboardStroke(usage: 0x2B)]
    self.uchr = uchr
    self.strokes = strokes
  }

  /// The strokes that type `character`, or `nil` if the layout cannot type it. A character of
  /// several scalars that has no key of its own is typed scalar by scalar.
  public func keystrokes(for character: Character) -> [KeyboardStroke]? {
    if let strokes = strokes[character] {
      return strokes
    }
    let scalars = character.unicodeScalars
    guard scalars.count > 1 else {
      return nil
    }
    var sequence: [KeyboardStroke] = []
    for scalar in scalars {
      guard let strokes = strokes[Character(scalar)] else {
        return nil
      }
      sequence += strokes
    }
    return sequence
  }

  /// What `strokes` type when pressed one after another, each key meeting whatever dead-key state
  /// the keys before it left behind.
  public func text(typedBy strokes: [KeyboardStroke]) -> String {
    var state: UInt32 = 0
    var typed = ""
    for stroke in strokes {
      let (text, next) = Self.translate(stroke, uchr: uchr, deadKeyState: state)
      typed += stroke.usage == Self.returnKey && text == "\r" ? "\n" : text
      state = next
    }
    return typed
  }

  // MARK: - Private

  private static let returnKey: UInt32 = 0x28

  /// The printing keys, as USB HID usages (page 0x07): letters and digits, space through slash,
  /// the ISO key beside left shift, and the two extra JIS keys. Usage 0x32 is left out: the
  /// layout data has no output for it, and puts the ISO key beside return at 0x31.
  private static let keys: [UInt32] = Array(0x04...0x27) + Array(0x2C...0x31) + Array(0x33...0x38) + [0x64, 0x87, 0x89]

  private static let modifiers: [KeyboardModifiers] = [[], .shift, .option, [.shift, .option]]

  /// Fewer modifiers first, and shift before option. `keys` is ascending, so of two keys that
  /// cost the same the one found first, with the lower usage, is kept.
  private static func cost(_ stroke: KeyboardStroke) -> Int {
    (stroke.modifiers.contains(.shift) ? 1 : 0) + (stroke.modifiers.contains(.option) ? 2 : 0)
  }

  private static func translate(_ stroke: KeyboardStroke, uchr: Data, deadKeyState: UInt32 = 0) -> (text: String, deadKeyState: UInt32) {
    // Carbon's `shiftKey` and `optionKey` event modifiers, shifted down a byte.
    let modifierState: UInt32 = (stroke.modifiers.contains(.shift) ? 0x02 : 0) | (stroke.modifiers.contains(.option) ? 0x08 : 0)
    var state = deadKeyState
    var length = 0
    var characters = [UniChar](repeating: 0, count: 8)
    let status = unsafe uchr.withUnsafeBytes { bytes -> OSStatus in
      guard let layout = unsafe bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
        return OSStatus(paramErr)
      }
      // This uchr data is indexed by HID usage, where macOS's is by virtual key code.
      return unsafe UCKeyTranslate(
        layout, UInt16(truncatingIfNeeded: stroke.usage), UInt16(kUCKeyActionDown), modifierState, 0, 0, &state,
        characters.count, &length, &characters)
    }
    guard status == noErr else {
      return ("", 0)
    }
    return unsafe (String(utf16CodeUnits: characters, count: min(length, characters.count)), state)
  }

  // MARK: - Validation

  /// Whether `uchr` has the layout header, and every table its keyboard types point at has the
  /// format it should and lies inside the data, along with everything those tables' own counts
  /// and offsets take in. `UCKeyTranslate` is given no length and follows the offsets it finds,
  /// so truncated or corrupted data would have it read out of bounds. What the entries of the
  /// tables refer to in one another is not checked.
  private static func isWellFormed(_ uchr: Data) -> Bool {
    let bytes = [UInt8](uchr)
    func u16(_ offset: Int) -> Int? {
      guard offset >= 0, offset + 2 <= bytes.count else { return nil }
      return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }
    func u32(_ offset: Int) -> Int? {
      guard let low = u16(offset), let high = u16(offset + 2) else { return nil }
      return low | high << 16
    }
    func contains(_ offset: Int, _ count: Int) -> Bool {
      offset >= 0 && count >= 0 && offset + count <= bytes.count
    }
    // UCKeyboardLayout: format, version, feature info offset, then the keyboard type headers.
    guard u16(0) == Int(kUCKeyLayoutHeaderFormat), let featureInfo = u32(4), let typeCount = u32(8), typeCount >= 1,
      featureInfo == 0 || contains(featureInfo, 8)
    else {
      return false
    }
    for type in 0..<typeCount {
      // UCKeyboardTypeHeader: first and last type, then five table offsets, the last three optional.
      let header = 12 + type * 28
      guard let modifiers = u32(header + 8), let tables = u32(header + 12), let records = u32(header + 16),
        let terminators = u32(header + 20), let sequences = u32(header + 24)
      else {
        return false
      }
      // UCKeyModifiersToTableNum: format, default table, count, then a table number per modifier state.
      guard u16(modifiers) == Int(kUCKeyModifiersToTableNumFormat), let modifierCount = u32(modifiers + 4),
        contains(modifiers + 8, modifierCount)
      else {
        return false
      }
      // UCKeyToCharTableIndex: format, table size, count, then an offset per table.
      guard u16(tables) == Int(kUCKeyToCharTableIndexFormat), let tableSize = u16(tables + 2), let tableCount = u32(tables + 4),
        contains(tables + 8, tableCount * 4)
      else {
        return false
      }
      for table in 0..<tableCount {
        guard let offset = u32(tables + 8 + table * 4), contains(offset, tableSize * 2) else {
          return false
        }
      }
      if records != 0 {
        // UCKeyStateRecordsIndex: format, count, then an offset per record. A record is four
        // 16-bit fields, then entries of four or eight bytes by its format.
        guard u16(records) == Int(kUCKeyStateRecordsIndexFormat), let recordCount = u16(records + 2),
          contains(records + 4, recordCount * 4)
        else {
          return false
        }
        for record in 0..<recordCount {
          guard let offset = u32(records + 4 + record * 4), let entryCount = u16(offset + 4), let format = u16(offset + 6),
            contains(offset + 8, entryCount * (format == Int(kUCKeyStateEntryTerminalFormat) ? 4 : 8))
          else {
            return false
          }
        }
      }
      if terminators != 0 {
        // UCKeyStateTerminators: format, count, then a character per state.
        guard u16(terminators) == Int(kUCKeyStateTerminatorsFormat), let count = u16(terminators + 2),
          contains(terminators + 4, count * 2)
        else {
          return false
        }
      }
      if sequences != 0 {
        // UCKeySequenceDataIndex: format, count, then count + 1 offsets from its start, each the
        // end of one sequence and the start of the next, which follow the offsets.
        guard u16(sequences) == Int(kUCKeySequenceDataIndexFormat), let count = u16(sequences + 2) else {
          return false
        }
        var previous = 4 + (count + 1) * 2
        for index in 0...count {
          guard let offset = u16(sequences + 4 + index * 2), offset >= previous, contains(sequences, offset) else {
            return false
          }
          previous = offset
        }
      }
    }
    return true
  }
}
