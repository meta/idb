/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

/// One thing VoiceOver spoke, as VoiceOver recorded it.
public struct VoiceOverSpokenEntry: Sendable {
  /// VoiceOver cuts each text it records to this many UTF-16 code units, whatever it spoke.
  public static let recordedTextLimit = 64

  /// The text as VoiceOver recorded it: its own wording, with role, state, value and hint, its parts joined by
  /// spaces.
  public let text: String

  public init(text: String) {
    self.text = text
  }

  /// Whether VoiceOver may have cut the text: it is as long as VoiceOver records. A text of exactly that length can
  /// also be whole, so this is a possibility, not a finding.
  public var mayBeCut: Bool {
    text.utf16.count >= Self.recordedTextLimit
  }
}
