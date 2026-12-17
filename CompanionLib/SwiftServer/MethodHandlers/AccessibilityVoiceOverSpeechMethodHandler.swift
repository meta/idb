/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBSimulatorAX
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf

/// Seam over the `CompanionAccessibility` read this handler drives, so the request wiring can be tested
/// against a double.
protocol AccessibilityVoiceOverSpeechReading: Sendable {
  func accessibilityVoiceOverSpeech(limit: Int) async throws -> VoiceOverSpeech
}

struct AccessibilityVoiceOverSpeechMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_AccessibilityVoiceOverSpeechRequest, context: ServerContext) async throws -> Idb_AccessibilityVoiceOverSpeechResponse {
    try await withRPCCancellation(context.cancellation) {
      try await Self.respond(to: request, using: commandExecutor.accessibility)
    }
  }

  /// Lifted out of `handle` so it can be tested without a `ServerContext`. A limit of 0 asks for the latest entry.
  static func respond(
    to request: Idb_AccessibilityVoiceOverSpeechRequest,
    using reader: any AccessibilityVoiceOverSpeechReading
  ) async throws -> Idb_AccessibilityVoiceOverSpeechResponse {
    let speech = try await reader.accessibilityVoiceOverSpeech(limit: max(Int(request.limit), 1))
    return .with {
      $0.entries = speech.entries.map { entry in
        .with {
          $0.text = entry.text
          $0.parts = entry.parts
          $0.timestamp = entry.time?.timeIntervalSince1970 ?? 0
          $0.truncationReason = entry.truncationReason.map(truncationReason) ?? .unspecified
        }
      }
    }
  }

  private static func truncationReason(_ reason: VoiceOverTruncationReason) -> Idb_AccessibilityVoiceOverSpeechResponse.Entry.TruncationReason {
    switch reason {
    case .beforeCapture: .beforeCapture
    case .notProvided: .notProvided
    case .stillArriving: .stillArriving
    case .unsupportedFormat: .unsupportedFormat
    case .unavailable: .unavailable
    }
  }
}
