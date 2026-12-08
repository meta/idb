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
import IDBTelemetry
import SwiftProtobuf

/// Seam over the `CompanionAccessibility` read this handler drives, so the request wiring can be tested
/// against a double.
protocol AccessibilityVoiceOverFocusReading: Sendable {
  func accessibilityVoiceOverFocus(options: AccessibilityRequestOptions) async throws -> AccessibilityElementsResponse
}

struct AccessibilityVoiceOverFocusMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_AccessibilityVoiceOverFocusRequest, context: ServerContext) async throws -> Idb_AccessibilityInfoResponse {
    try await withRPCCancellation(context.cancellation) {
      try await Self.respond(to: request, using: commandExecutor.accessibility)
    }
  }

  /// Lifted out of `handle` so it can be tested without a `ServerContext`.
  static func respond(
    to request: Idb_AccessibilityVoiceOverFocusRequest,
    using reader: any AccessibilityVoiceOverFocusReading
  ) async throws -> Idb_AccessibilityInfoResponse {
    let format = AccessibilityInfoRequestTranslation.outputFormat(from: request.format)
    let response = try await reader.accessibilityVoiceOverFocus(options: try options(from: request, format: format))
    AccessibilityReadTelemetry.record(response, into: CallTelemetry.current)
    let json = try json(for: response, format: format)
    return .with {
      $0.json = json
    }
  }

  /// A point read's bytes, except that no element is `null`: `JSONSerialization` refuses a bare null, and a point
  /// read never answers without an element.
  static func json(for response: AccessibilityElementsResponse, format: AccessibilityOutputFormat) throws -> String {
    if case .empty = response.elements, format != .complete {
      return "null"
    }
    let data = try AccessibilityInfoRequestTranslation.responseJSON(from: response, format: format)
    guard let json = String(data: data, encoding: .utf8) else {
      throw RPCError(code: .internalError, message: "the accessibility response encoded to \(data.count) bytes that are not UTF-8")
    }
    return json
  }

  /// As a point read's keys: an empty list is the default set, and a list naming no key the reader knows is
  /// refused rather than read as the default set.
  static func options(from request: Idb_AccessibilityVoiceOverFocusRequest, format: AccessibilityOutputFormat) throws -> AccessibilityRequestOptions {
    let mappedKeys = AXKeys.requested(request.keys)
    if !request.keys.isEmpty && mappedKeys.isEmpty {
      throw RPCError(code: .invalidArgument, message: "no recognized accessibility keys in \(request.keys)")
    }
    return AccessibilityRequestOptions(format: format, keys: mappedKeys.isEmpty ? AXKeys.defaultSet : mappedKeys)
  }
}
