/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorAX
import FBSimulatorControl
import Foundation
import GRPCCore
import IDBGRPCSwift

/// Seam over the six `CompanionAccessibility` actions this handler drives, so the request-to-action
/// wiring can be tested against a double.
protocol AccessibilityActing {
  func accessibilityWait(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    timeout: TimeInterval,
    pollInterval: TimeInterval
  ) async throws

  func accessibilityTap(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    expectedValue: String?,
    expectedKey: AXSearchableKey,
    waitForSettle: Bool
  ) async throws

  func accessibilityScroll(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    direction: AccessibilityScrollDirection,
    waitForSettle: Bool
  ) async throws

  func accessibilitySetValue(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    value: String,
    waitForSettle: Bool
  ) async throws

  func accessibilityDrag(
    from source: AccessibilityElementQuery,
    to destination: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    options: DragOptions
  ) async throws

  func accessibilityPerformCustomAction(
    named name: String,
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend
  ) async throws
}

struct AccessibilityActionMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_AccessibilityActionRequest, context: ServerContext) async throws -> Idb_AccessibilityActionResponse {
    try await Self.respond(to: request, using: commandExecutor.accessibility)
  }

  /// Lifted out of `handle` so it can be tested without a `ServerContext`.
  static func respond(
    to request: Idb_AccessibilityActionRequest,
    using commandExecutor: any AccessibilityActing
  ) async throws -> Idb_AccessibilityActionResponse {
    switch try AccessibilityActionRequestTranslation.action(from: request) {
    case let .wait(query, backend, timeout, pollInterval):
      return try await AccessibilityActionRequestTranslation.waitResponse {
        try await commandExecutor.accessibilityWait(query: query, backend: backend, timeout: timeout, pollInterval: pollInterval)
      }
    case let .tap(query, backend, expectedValue, expectedKey, waitForSettle):
      try await commandExecutor.accessibilityTap(
        query: query, backend: backend, expectedValue: expectedValue, expectedKey: expectedKey,
        waitForSettle: waitForSettle)
    case let .scroll(query, backend, direction, waitForSettle):
      try await commandExecutor.accessibilityScroll(
        query: query, backend: backend, direction: direction, waitForSettle: waitForSettle)
    case let .setValue(query, backend, value, waitForSettle):
      try await commandExecutor.accessibilitySetValue(
        query: query, backend: backend, value: value, waitForSettle: waitForSettle)
    case let .customAction(query, backend, name):
      try await commandExecutor.accessibilityPerformCustomAction(named: name, query: query, backend: backend)
    case let .drag(source, destination, backend, options):
      try await commandExecutor.accessibilityDrag(
        from: source, to: destination, backend: backend, options: options)
    }
    return .init()
  }
}
