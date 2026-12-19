/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreGraphics
import FBControlCore
import FBSimulatorBridgeProtocol
import FBSimulatorControl

struct AXWriteTarget: Equatable {
  let point: CGPoint
  let pid: pid_t?
  let assertion: AXBridgeWriteAssertion?
  let extraAssertion: AXBridgeWriteAssertion?

  init(
    point: CGPoint,
    pid: pid_t?,
    assertion: AXBridgeWriteAssertion?,
    extraAssertion: AXBridgeWriteAssertion? = nil
  ) {
    self.point = point
    self.pid = pid
    self.assertion = assertion
    self.extraAssertion = extraAssertion
  }
}

extension AXBridgeTreeReader {
  func writeTarget(
    for query: AccessibilityElementQuery,
    operation: String,
    callerAssertion: TapOptions.Assertion? = nil
  ) async throws -> AXWriteTarget {
    switch query {
    case let .point(point):
      if let callerAssertion {
        try await assertBeforeWriting(callerAssertion, atPoint: point)
      }
      return AXWriteTarget(point: point, pid: nil, assertion: nil)
    case let .marker(value, key, _, ignoresCase):
      // Writes resolve against the structural tree: a semantic traversal can omit the element a marker names.
      let read = try await readRawTree(
        for: query,
        attributes: nil,
        explainUnreachable: false,
        traversal: .viewHierarchy,
        clientType: AccessibilityRequestOptions.unconfiguredClientType,
        queryTimeout: nil
      )
      await warnIfTruncated(read.truncated)
      var keys = AXKeys.defaultSet.union([key.serializationKey])
      if let callerAssertion {
        keys.insert(callerAssertion.key.serializationKey)
        let items = AXTreeWalk.describeElementsWithNodes(fromTree: read.tree, keys: keys, pid: read.pid)
        switch AXTreeWalk.markerTarget(in: items, markerValue: value, key: key, ignoresCase: ignoresCase, matching: callerAssertion) {
        case let .resolved(match, node, x, y):
          let assertions = Self.derivedAssertions(from: match, node: node, key: key, callerAssertion: callerAssertion)
          return AXWriteTarget(
            point: CGPoint(x: x, y: y),
            pid: read.pid,
            assertion: assertions.assertion,
            extraAssertion: assertions.extraAssertion
          )
        case let .assertionMismatch(match):
          throw mismatchError(for: callerAssertion, against: match)
        case let .ambiguous(count):
          throw UIAutomationError.elementAmbiguous(
            backend: backend,
            key: key.rawValue,
            value: value,
            expectedKey: callerAssertion.key.rawValue,
            expectedValue: callerAssertion.value,
            count: count
          )
        case .offScreen:
          throw UIAutomationError.elementNotOnScreen(backend: backend, key: key.rawValue, value: value)
        case .notFound:
          throw UIAutomationError.elementNotFound(backend: backend, key: key.rawValue, value: value)
        }
      }
      let elements = AXTreeWalk.describeAllElements(
        fromTree: read.tree,
        keys: keys,
        nestedFormat: false,
        pid: read.pid
      )
      switch AXTreeWalk.markerTarget(inElements: elements, markerValue: value, key: key, ignoresCase: ignoresCase) {
      case let .resolved(match, x, y):
        // Marker lookup is a substring match, but the guest's safety check is equality. Assert the
        // matched element's actual value rather than the substring the caller searched for.
        return AXWriteTarget(
          point: CGPoint(x: x, y: y),
          pid: read.pid,
          assertion: Self.derivedAssertion(from: match, key: key)
        )
      case .offScreen:
        throw UIAutomationError.elementNotOnScreen(backend: backend, key: key.rawValue, value: value)
      case .notFound:
        throw UIAutomationError.elementNotFound(backend: backend, key: key.rawValue, value: value)
      }
    case .frontmost, .application:
      throw UIAutomationError.pointOrMarkerRequired(backend: backend, operation: operation)
    }
  }

  func emptyWriteTargetError(for query: AccessibilityElementQuery, at point: CGPoint) -> UIAutomationError {
    guard case let .marker(value, key, _, _) = query else {
      return .noElementAtPoint(backend: backend, x: Double(point.x), y: Double(point.y))
    }
    return .elementMoved(backend: backend, key: key.rawValue, value: value)
  }

  private static func derivedAssertion(
    from match: AccessibilityDocumentElement,
    key: AXSearchableKey
  ) -> AXBridgeWriteAssertion? {
    guard let node = AXWire.Node(assertableSearchKey: key), let actual = match.searchableValue(for: key) else {
      return nil
    }
    return AXBridgeWriteAssertion(key: node, value: actual)
  }

  private static func derivedAssertions(
    from match: AccessibilityDocumentElement,
    node: BridgeAXNode,
    key: AXSearchableKey,
    callerAssertion: TapOptions.Assertion
  ) -> (assertion: AXBridgeWriteAssertion?, extraAssertion: AXBridgeWriteAssertion?) {
    let primary = derivedAssertion(from: match, key: key)
    let secondary: AXBridgeWriteAssertion? =
      switch callerAssertion.key {
      case .role:
        AXBridgeSnapshotDecoder.roleAssertion(of: node)
      default:
        derivedAssertion(from: match, key: callerAssertion.key)
      }
    guard let secondary else {
      return (primary, nil)
    }
    guard let primary else {
      return (secondary, nil)
    }
    if primary.key == secondary.key {
      return (primary, nil)
    }
    return (primary, secondary)
  }

  private func assertBeforeWriting(_ assertion: TapOptions.Assertion, atPoint point: CGPoint) async throws {
    let options = AccessibilityRequestOptions(keys: AXKeys.defaultSet.union([assertion.key.serializationKey]))
    guard let response = try await hitTest(at: point, options: options),
      let element = response.elements.elements.first
    else {
      throw UIAutomationError.noElementAtPoint(backend: backend, x: Double(point.x), y: Double(point.y))
    }
    try validate(assertion, against: element)
  }

  private func validate(
    _ assertion: TapOptions.Assertion,
    against element: AccessibilityDocumentElement
  ) throws {
    let actual = element.searchableValue(for: assertion.key) ?? ""
    guard actual == assertion.value else {
      throw mismatchError(for: assertion, against: element)
    }
  }

  private func mismatchError(
    for assertion: TapOptions.Assertion,
    against element: AccessibilityDocumentElement
  ) -> UIAutomationError {
    .valueMismatch(
      backend: backend,
      key: assertion.key.rawValue,
      expected: assertion.value,
      actual: element.searchableValue(for: assertion.key) ?? ""
    )
  }
}
