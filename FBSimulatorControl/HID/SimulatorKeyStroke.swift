/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

internal import FBKeyboardCore

typealias SimulatorKeyModifiers = KeyboardModifiers
typealias SimulatorKeyStroke = KeyboardStroke

/// Maps a character to the key strokes that type it on a hardware keyboard layout.
protocol SimulatorKeyboardLayoutTable: Sendable {
  /// The strokes that type `character` on `layout`, in order, or `nil` if the layout cannot type
  /// it. More than one stroke is a dead-key sequence.
  func keystrokes(for character: Character, layout: SimulatorKeyboardLayout) -> [SimulatorKeyStroke]?

  /// What `strokes` type on `layout` when pressed one after another, for a table that can tell.
  /// Dead keys make that differ from the characters the strokes were looked up for.
  func text(typedBy strokes: [SimulatorKeyStroke], layout: SimulatorKeyboardLayout) -> String?
}

extension SimulatorKeyboardLayoutTable {
  func text(typedBy strokes: [SimulatorKeyStroke], layout: SimulatorKeyboardLayout) -> String? {
    nil
  }
}

/// The US ANSI table. It knows no other layout, so it answers for US ANSI whichever one is asked
/// for. A character it has no key for is looked up in `fallback`, if there is one.
struct SimulatorUSKeyboardLayoutTable: SimulatorKeyboardLayoutTable {
  var fallback: (any SimulatorKeyboardLayoutTable)?

  func keystrokes(for character: Character, layout: SimulatorKeyboardLayout) -> [SimulatorKeyStroke]? {
    KeyboardUSLayoutMap.stroke(for: character).map { [$0] } ?? fallback?.keystrokes(for: character, layout: layout)
  }

  func text(typedBy strokes: [SimulatorKeyStroke], layout: SimulatorKeyboardLayout) -> String? {
    fallback?.text(typedBy: strokes, layout: layout)
  }
}
