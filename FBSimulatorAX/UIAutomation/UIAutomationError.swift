/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBSimulatorControl
import Foundation

/// A failure of a UI-automation *query*, raised the same way by every backend.
///
/// `UIAutomation` is a protocol, so a caller holding one does not statically know which backend is
/// serving it. These conditions — the element isn't there, the point is empty, the wait elapsed, the
/// target shape is wrong for the verb, the backend doesn't implement it — are facts about the query,
/// not about a transport, so they are one type with a `backend` tag rather than one enum per backend.
/// That is what lets `catch UIAutomationError.elementNotFound` work regardless of the backend in
/// hand. Failures that genuinely belong to one transport (a missing guest binary or a dead
/// accessibility dispatcher) stay in that backend's own error type.
///
/// A case appends remediation only where that remedy plausibly applies to it. `applicationUnavailable`
/// is the one condition `ApplicationAccessibilityEnabled` addresses; a point that is empty and a marker
/// that never appeared are not accessibility-configuration problems, and telling a reader they might be
/// is what makes the advice ignorable on the case where it is right.
public enum UIAutomationError: LocalizedError, CustomStringConvertible, Sendable {
  /// No element matched the marker `value` for `key`.
  case elementNotFound(backend: UIAutomationBackend, key: String, value: String)
  /// A marker matched an element, but it reports no on-screen frame — off-screen or still settling —
  /// so there is no point to interact with. Distinct from `elementNotFound`: the element exists.
  case elementNotOnScreen(backend: UIAutomationBackend, key: String, value: String)
  /// A read answered without geometry: no element, or an element carrying no frame. Distinct from
  /// `elementNotOnScreen`, which is about an element whose frame puts it out of reach — here there is no
  /// frame to judge. It names whichever target shape was asked, because a frame can be read of a whole
  /// tree as well as of a marker.
  case frameUnavailable(backend: UIAutomationBackend, query: AccessibilityElementQuery)
  /// No element sits at the requested point. A successful read of empty space, raised as an error only
  /// because `describe(.point:)` has to answer with an element — so it carries no remediation, there
  /// being nothing wrong to remedy.
  case noElementAtPoint(backend: UIAutomationBackend, x: Double, y: Double)
  /// The wait for a marker element elapsed.
  case timedOut(backend: UIAutomationBackend, key: String, value: String, timeout: TimeInterval, diagnostics: AccessibilitySearchDiagnostics? = nil)
  /// A verb that requires a marker target was given a point or a whole-tree query.
  case markerRequired(backend: UIAutomationBackend, operation: String)
  /// A verb that requires a point or marker target was given a whole-tree query.
  case pointOrMarkerRequired(backend: UIAutomationBackend, operation: String)
  /// A wait was given a negative poll interval, which has no meaning and would trap the sleep timer.
  case invalidPollInterval(backend: UIAutomationBackend, pollInterval: TimeInterval)
  /// A verb this backend does not implement.
  case operationUnsupported(backend: UIAutomationBackend, operation: String)
  /// A read found no tree: the pid is not a live app, or its accessibility server never started. `pid` is
  /// nil when the read resolved no application to name — a point read that nothing answered.
  /// `bundleID` is the app the simulator was running with that pid when the failure was reported, or nil
  /// when it was running none; it is only ever printed beside the pid.
  case applicationUnavailable(backend: UIAutomationBackend, pid: pid_t?, bundleID: String? = nil)
  /// The application has an accessibility server and did not answer in time. A fact about the
  /// application rather than the transport, like `applicationUnavailable`, and held apart from it because
  /// the application has not gone away — so it is a wait, not a reconfiguration.
  /// `bundleID` is as for `applicationUnavailable`.
  case applicationNotResponding(backend: UIAutomationBackend, pid: pid_t?, bundleID: String? = nil)
  /// A `tap` asserted the element's value for `key` (via `TapOptions.assertion`) before tapping, but
  /// the element's actual value did not match.
  case valueMismatch(backend: UIAutomationBackend, key: String, expected: String, actual: String)
  /// More than one framed element in the winning match tier satisfied both the marker and the
  /// caller's assertion, so no unique target could be chosen.
  case elementAmbiguous(
    backend: UIAutomationBackend,
    key: String,
    value: String,
    expectedKey: String,
    expectedValue: String,
    count: Int
  )
  /// A write resolved its target by reading a tree and then acted on the point that element occupied,
  /// and by the time it landed the element there was no longer the one the query named. Distinct from
  /// `elementNotFound`, which is a marker that matched nothing at all: this one matched, and then the
  /// screen moved out from under it.
  case elementMoved(backend: UIAutomationBackend, key: String, value: String)
  /// A write was sent to the application and failed without confirming whether it landed. The message
  /// is `underlying`'s own. `idempotent` says whether sending the same write again converges on the same
  /// state, as setting a value does, or may repeat it, as a press may.
  case writeUnconfirmed(backend: UIAutomationBackend, idempotent: Bool, underlying: any Error)

  /// The caller explicitly named a traversal that cannot answer keys they also asked for. Refused up
  /// front rather than attempted: the read would time out in the guest, not fail cleanly.
  case traversalCannotAnswer(backend: UIAutomationBackend, traversal: String, keys: [String])
  /// A read named a client but also a traversal that builds no translator request, so the client could not
  /// be applied.
  case clientNeedsTranslatorVocabulary(backend: UIAutomationBackend, traversal: String)

  public var description: String { errorDescription ?? "UIAutomationError" }

  public var errorDescription: String? {
    switch self {
    case let .elementNotFound(backend, key, value):
      return "\(backend.displayName) found no element whose \(key) contains \"\(value)\""
    case let .elementNotOnScreen(backend, key, value):
      return "\(backend.displayName) matched an element whose \(key) contains \"\(value)\", but it is off-screen"
    case let .frameUnavailable(backend, query):
      return "\(backend.displayName) read \(query), but the result had no frame"
    case let .noElementAtPoint(backend, x, y):
      return "\(backend.displayName) found no element at (\(x), \(y))"
    case let .timedOut(backend, key, value, timeout, _):
      return "\(backend.displayName) timed out after \(timeout)s waiting for an element whose \(key) contains \"\(value)\""
    case let .markerRequired(_, operation):
      return "\(operation) requires a marker target, not a point or a whole-tree query"
    case let .pointOrMarkerRequired(_, operation):
      return "\(operation) requires a point or marker target, not a whole-tree query"
    case let .invalidPollInterval(backend, pollInterval):
      return "\(backend.displayName) was given a negative poll interval (\(pollInterval)s); it must be zero or positive"
    case let .operationUnsupported(backend, operation):
      return "\(operation) is not supported over \(backend.inlineName)"
    case let .applicationUnavailable(backend, pid, bundleID):
      return "\(backend.displayName) could not read the application \(Self.pidPhrase(pid)): it is not a running app, or its accessibility server has not started. \(Self.naming(pid, bundleID).map { "\($0). " } ?? "")\(AccessibilityGuidance.accessibilityServer)"
    case let .applicationNotResponding(_, pid, bundleID):
      let message = "The application \(Self.pidPhrase(pid)) did not respond to an accessibility request before it timed out"
      return Self.naming(pid, bundleID).map { "\(message). \($0)." } ?? message
    case let .valueMismatch(backend, key, expected, actual):
      return "\(backend.displayName) expected \(key) to equal \"\(expected)\" before tapping, but it was \"\(actual)\""
    case let .elementAmbiguous(backend, key, value, expectedKey, expectedValue, count):
      return "\(backend.displayName) found \(count) elements whose \(key) matches \"\(value)\" with \(expectedKey) equal to \"\(expectedValue)\"; the target is ambiguous"
    case let .elementMoved(backend, key, value):
      return "\(backend.displayName) found an element whose \(key) contains \"\(value)\", but it moved before the write, so nothing was written"
    case let .writeUnconfirmed(_, _, underlying):
      return underlying.localizedDescription
    case let .traversalCannotAnswer(_, traversal, keys):
      return "the \(traversal) traversal cannot read \(keys.joined(separator: ", ")); drop --traversal to let the backend choose, or name view-hierarchy"
    case let .clientNeedsTranslatorVocabulary(_, traversal):
      return "a client applies only to the semantic traversal: the \(traversal) traversal reads XCTest's attributes and makes no translator request; drop --traversal to let the backend choose, or name semantic"
    }
  }

  /// How a message refers to the application it is about. A read that resolved nothing has no pid to
  /// print, and saying where it looked beats printing a zero.
  private static func pidPhrase(_ pid: pid_t?) -> String {
    guard let pid else {
      return "at that point"
    }
    return "with pid \(pid)"
  }

  /// Names the app behind a pid in a sentence of its own after the one carrying the pid, never inside
  /// it: callers match that sentence, some of them against the whole message.
  private static func naming(_ pid: pid_t?, _ bundleID: String?) -> String? {
    guard let pid, let bundleID else {
      return nil
    }
    return "Pid \(pid) is \(bundleID)"
  }
}

public extension UIAutomationBackend {
  /// How this backend names itself part-way through a sentence, rather than at the start of one.
  ///
  /// `displayName` leads with a capitalised "The" because nearly every message opens with it. A message
  /// that names the backend mid-sentence needs the article in lower case, and needs not to append a
  /// second "backend" to a phrase that already ends in one.
  var inlineName: String {
    let name = displayName
    return name.prefix(1).lowercased() + name.dropFirst()
  }

  /// How this backend names itself in an error a user reads.
  var displayName: String {
    switch self {
    case .accessibility:
      return "The accessibility backend"
    case .coreSimulatorAccessibility:
      return "The ax-coresimulator backend"
    case .axBridge:
      return "The axbridge backend"
    }
  }
}
