/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreServices
import Foundation

/// A HID-indexed layout with shift/option layers and a circumflex dead key.
/// Each state record has one terminal entry for the pending circumflex state.
enum KeyboardLayoutFixture {
  static func data() -> Data {
    let keyCount = 0x90
    let modifierOffset = 40
    let tableIndexOffset = modifierOffset + 24
    let tablesOffset = tableIndexOffset + 24
    let recordsOffset = tablesOffset + 4 * keyCount * 2
    let records = recordsOffset + 16
    var bytes = [UInt8](repeating: 0, count: records + 3 * 12)

    func u16(_ offset: Int, _ value: Int) {
      bytes[offset] = UInt8(truncatingIfNeeded: value)
      bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }
    func u32(_ offset: Int, _ value: Int) {
      u16(offset, value)
      u16(offset + 2, value >> 16)
    }

    u16(0, Int(kUCKeyLayoutHeaderFormat))
    u16(2, 0x0100)
    u32(8, 1)
    u32(20, modifierOffset)
    u32(24, tableIndexOffset)
    u32(28, recordsOffset)
    u16(modifierOffset, Int(kUCKeyModifiersToTableNumFormat))
    u32(modifierOffset + 4, 16)
    for state in 0..<16 {
      bytes[modifierOffset + 8 + state] = UInt8((state & 2 == 0 ? 0 : 1) + (state & 8 == 0 ? 0 : 2))
    }
    u16(tableIndexOffset, Int(kUCKeyToCharTableIndexFormat))
    u16(tableIndexOffset + 2, keyCount)
    u32(tableIndexOffset + 4, 4)
    for table in 0..<4 {
      let offset = tablesOffset + table * keyCount * 2
      u32(tableIndexOffset + 8 + table * 4, offset)
      for key in 0..<keyCount {
        u16(offset + key * 2, 0xFFFF)
      }
      let letters = [0x61, 0x41, 0xE6, 0xC6]
      for key in [0x04, 0x14] {
        u16(offset + key * 2, letters[table])
      }
      u16(offset + 0x08 * 2, 0x4001)
      u16(offset + 0x2F * 2, 0x4000)
      u16(offset + 0x2C * 2, 0x4002)
      u16(offset + 0x28 * 2, 0x0D)
      u16(offset + 0x2B * 2, 0x09)
      u16(offset + 0x0A * 2, 0x915)
      u16(offset + 0x0B * 2, 0x93F)
    }
    u16(recordsOffset, Int(kUCKeyStateRecordsIndexFormat))
    u16(recordsOffset + 2, 3)
    for (index, values) in [(0, (0xFFFF, 1, 0x5E)), (1, (0x65, 0, 0xEA)), (2, (0x20, 0, 0x5E))] {
      let offset = records + index * 12
      u32(recordsOffset + 4 + index * 4, offset)
      u16(offset, values.0)
      u16(offset + 2, values.1)
      u16(offset + 4, 1)
      u16(offset + 6, Int(kUCKeyStateEntryTerminalFormat))
      u16(offset + 8, 1)
      u16(offset + 10, values.2)
    }
    return Data(bytes)
  }
}
