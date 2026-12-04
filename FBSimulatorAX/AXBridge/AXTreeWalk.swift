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
import Foundation

/// Walks an axbridge `BridgeAXNode` tree and provides marker matching and
/// frame-centre geometry. Per-node serialization is delegated to
/// `AXNodeSerializer`.
enum AXTreeWalk {

  /// Serializes a node tree into the schema, tagging each element with `pid`. The
  /// result is unfiltered so a caller can keep both the whole walk and the reported subset.
  static func describeAllElements(fromTree tree: BridgeAXNode, keys: Set<AXKeys>, nestedFormat: Bool, pid: pid_t) -> [AccessibilityDocumentElement] {
    AXNodeSerializer.recursiveDescription(
      fromSnapshot: snapshot(fromTree: tree, pid: pid), serialization: AXSerialization(keys: keys, nested: nestedFormat),
      collector: nil, seenPids: nil)
  }

  /// The snapshot a serialization consumes, decoded from a node tree the guest has already fetched.
  static func snapshot(fromTree tree: BridgeAXNode, pid: pid_t) -> AXElementSnapshot {
    AXBridgeSnapshotDecoder.snapshot(fromTree: tree, pid: pid)
  }

  /// The bounds a whole-tree read's frames are relative to, taken from the root node's own frame — for
  /// an application read the root is the application element, which spans the screen. `nil` when the
  /// root reports no usable frame, so an unknown screen is reported as unknown rather than as zero.
  ///
  /// Decodes the frame as the serializer's snapshots do, so this cannot disagree with the frames on the
  /// elements it describes.
  static func screenInfo(fromTree tree: BridgeAXNode) -> AccessibilityScreenInfo? {
    let frame = AXBridgeSnapshotDecoder.snapshot(fromNode: tree, pid: 0).frame
    guard frame.width > 0, frame.height > 0 else {
      return nil
    }
    return AccessibilityScreenInfo(width: Double(frame.width), height: Double(frame.height))
  }

  /// Serializes `tree` flat, keeping each element paired with the wire node it came from.
  static func describeElementsWithNodes(
    fromTree tree: BridgeAXNode,
    keys: Set<AXKeys>,
    pid: pid_t
  ) -> [(element: AccessibilityDocumentElement, node: BridgeAXNode)] {
    var pairs: [(AccessibilityDocumentElement, BridgeAXNode)] = []
    func visit(_ node: BridgeAXNode) {
      let snapshot = AXBridgeSnapshotDecoder.snapshot(fromNode: node, pid: pid)
      let element = AXNodeSerializer.decoratedElement(
        forSnapshot: snapshot, keys: keys, collector: nil, seenPids: nil, isRemote: false)
      pairs.append((element, node))
      for child in node.children ?? [] {
        visit(child)
      }
    }
    visit(tree)
    return pairs
  }

  /// The element a marker names: the first whose `key` value equals `markerValue`, otherwise the first
  /// that contains it, via `AccessibilityMatch` so a marker and `--match` agree on what "contains" means.
  static func matchingElement(
    inElements elements: [AccessibilityDocumentElement],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false
  ) -> AccessibilityDocumentElement? {
    preferredMatches(
      in: elements, element: { $0 }, markerValue: markerValue, key: key, ignoresCase: ignoresCase,
      stopAtFirstExact: true
    ) { $0 }.matches.first
  }

  /// The winning tier's matches accepted by `resolve`: every accepted match whose `key` value equals
  /// `markerValue` when any does, otherwise every accepted match that contains it. `matched` is whether
  /// anything matched the marker, accepted or not.
  private static func preferredMatches<Item, Resolved>(
    in items: [Item],
    element: (Item) -> AccessibilityDocumentElement,
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool,
    stopAtFirstExact: Bool = false,
    resolve: (Item) -> Resolved?
  ) -> (matches: [Resolved], matched: Bool) {
    let predicate = AccessibilityMatch(value: markerValue, key: key, ignoresCase: ignoresCase)
    var matched = false
    var exact: [Resolved] = []
    var containing: [Resolved] = []
    for item in items {
      guard let value = element(item).searchableValue(for: key) else {
        continue
      }
      if let predicate, !predicate.matches(value) {
        continue
      }
      matched = true
      guard let resolved = resolve(item) else {
        continue
      }
      // An empty marker matches every element carrying the key, so every accepted match shares the top tier.
      if let predicate, !isEqual(value, to: predicate) {
        if exact.isEmpty {
          containing.append(resolved)
        }
        continue
      }
      exact.append(resolved)
      if stopAtFirstExact {
        return (exact, true)
      }
    }
    return (exact.isEmpty ? containing : exact, matched)
  }

  private static func isEqual(_ value: String, to predicate: AccessibilityMatch) -> Bool {
    guard predicate.ignoresCase else {
      return value == predicate.value
    }
    return value.caseInsensitiveCompare(predicate.value) == .orderedSame
  }

  /// Searches in order, retaining only nonmatching values of `key` visited before the first match.
  static func search(
    inElements elements: [AccessibilityDocumentElement],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false
  ) -> AccessibilitySearchResult<AccessibilityDocumentElement> {
    let predicate = AccessibilityMatch(value: markerValue, key: key, ignoresCase: ignoresCase)
    var diagnostics = AccessibilitySearchDiagnostics()
    for element in elements {
      guard let value = element.searchableValue(for: key) else {
        continue
      }
      // An empty marker matches every element carrying the requested key.
      if predicate?.matches(value) ?? true {
        return AccessibilitySearchResult(match: element, diagnostics: diagnostics)
      }
      diagnostics.record(value)
    }
    return AccessibilitySearchResult(match: nil, diagnostics: diagnostics)
  }

  /// The outcome of resolving a marker to a point: a match with no usable frame is distinguished from no
  /// match.
  enum MarkerResolution: Equatable {
    /// No serialized element's `key` value contains the marker.
    case notFound
    /// A matching element exists, but none has a usable frame.
    case offScreen
    /// The marker matched an element with a usable frame; its centre point.
    case resolved(x: Double, y: Double)
  }

  /// A write's target for a marker: the element it names and the centre of that element's frame.
  enum MarkerTarget {
    /// No serialized element's `key` value contains the marker.
    case notFound
    /// A matching element exists, but none has a usable frame.
    case offScreen
    case resolved(AccessibilityDocumentElement, x: Double, y: Double)
  }

  /// Outcome of resolving an asserted marker write against wire nodes.
  enum AssertedMarkerTarget {
    case notFound
    case offScreen
    case assertionMismatch(AccessibilityDocumentElement)
    case ambiguous(count: Int)
    case resolved(AccessibilityDocumentElement, node: BridgeAXNode, x: Double, y: Double)
  }

  /// Resolves `markerValue` among the matching elements that have a usable frame, preferring one equal
  /// to it as `matchingElement` does, and reports whether a match without a usable frame existed so a
  /// caller can tell an off-screen element apart from an absent one. The point and the element come
  /// from one match, so a write cannot assert on one element and tap another.
  static func markerTarget(
    inElements elements: [AccessibilityDocumentElement],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false
  ) -> MarkerTarget {
    let (matches, matched) = preferredMatches(
      in: elements, element: { $0 }, markerValue: markerValue, key: key, ignoresCase: ignoresCase,
      stopAtFirstExact: true
    ) { element -> MarkerTarget? in
      frameCentre(of: element).map { .resolved(element, x: $0.x, y: $0.y) }
    }
    return matches.first ?? (matched ? .offScreen : .notFound)
  }

  /// Resolves `markerValue` among framed elements that also satisfy `assertion`, keeping exact-before-
  /// containing tiers and refusing more than one framed match in the winning tier.
  static func markerTarget(
    in items: [(element: AccessibilityDocumentElement, node: BridgeAXNode)],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false,
    matching assertion: TapOptions.Assertion
  ) -> AssertedMarkerTarget {
    var matchedAssertionOffScreen = false
    let (matches, matched) = preferredMatches(
      in: items, element: \.element, markerValue: markerValue, key: key, ignoresCase: ignoresCase
    ) { item -> AssertedMarkerTarget? in
      guard (item.element.searchableValue(for: assertion.key) ?? "") == assertion.value else {
        return nil
      }
      guard let centre = frameCentre(of: item.element) else {
        matchedAssertionOffScreen = true
        return nil
      }
      return .resolved(item.element, node: item.node, x: centre.x, y: centre.y)
    }
    if matches.count == 1 {
      return matches[0]
    }
    if matches.count > 1 {
      return .ambiguous(count: matches.count)
    }
    guard matched else {
      return .notFound
    }
    if matchedAssertionOffScreen {
      return .offScreen
    }
    switch markerTarget(inElements: items.map(\.element), markerValue: markerValue, key: key, ignoresCase: ignoresCase) {
    case let .resolved(match, _, _):
      return .assertionMismatch(match)
    case .offScreen:
      return .offScreen
    case .notFound:
      return .notFound
    }
  }

  /// `markerTarget` without the element.
  static func resolveMarker(
    inElements elements: [AccessibilityDocumentElement],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false
  ) -> MarkerResolution {
    switch markerTarget(inElements: elements, markerValue: markerValue, key: key, ignoresCase: ignoresCase) {
    case .notFound:
      return .notFound
    case .offScreen:
      return .offScreen
    case let .resolved(_, x, y):
      return .resolved(x: x, y: y)
    }
  }

  private static func frameCentre(of element: AccessibilityDocumentElement) -> (x: Double, y: Double)? {
    // A zero-area frame counts as no frame: an element whose frame never reached the wire is normalized
    // to zero on the way in and would otherwise resolve to the origin.
    guard let frame = element.frame ?? nil,
      let x = frame.x, let y = frame.y, let width = frame.width, let height = frame.height,
      width > 0, height > 0
    else {
      return nil
    }
    return (x + width / 2, y + height / 2)
  }

  /// The centre of the first matching element with a usable frame, or `nil` when the marker matches
  /// nothing *or* every match is off-screen. A `resolveMarker` wrapper for the `wait` poll, which
  /// treats both nil cases alike (keep polling); tap/set-value call `resolveMarker` directly to tell an
  /// off-screen match from a genuine miss.
  static func frameCenter(
    inElements elements: [AccessibilityDocumentElement],
    markerValue: String,
    key: AXSearchableKey,
    ignoresCase: Bool = false
  ) -> (x: Double, y: Double)? {
    guard case let .resolved(x, y) = resolveMarker(inElements: elements, markerValue: markerValue, key: key, ignoresCase: ignoresCase) else {
      return nil
    }
    return (x, y)
  }
}
