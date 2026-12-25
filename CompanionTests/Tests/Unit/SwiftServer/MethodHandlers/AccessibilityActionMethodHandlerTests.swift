/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import CoreGraphics
@preconcurrency import FBControlCore
import FBSimulatorAX
@preconcurrency import FBSimulatorControl
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing

/// Records what the handler hands the command executor, so a test can read it without a simulator.
/// `IDBCommandExecutor` is a `public final class`; `AccessibilityActing` is the seam the handler is
/// written against, and this double stands in for it.
private final class RecordingAccessibilityActor: AccessibilityActing {
  private(set) var backend: UIAutomationBackend?
  private(set) var tapped: AccessibilityElementQuery?
  private(set) var scrolled: AccessibilityElementQuery?
  private(set) var scrolledDirection: AccessibilityScrollDirection?
  private(set) var valueSetOn: AccessibilityElementQuery?
  private(set) var valueSet: String?
  private(set) var draggedFrom: AccessibilityElementQuery?
  private(set) var draggedTo: AccessibilityElementQuery?
  private(set) var customActionOn: AccessibilityElementQuery?
  private(set) var customActionName: String?
  private(set) var waitForSettle: Bool?

  func accessibilityWait(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    timeout: TimeInterval,
    pollInterval: TimeInterval
  ) async throws {
    self.backend = backend
  }

  func accessibilityTap(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    expectedValue: String?,
    expectedKey: AXSearchableKey,
    waitForSettle: Bool
  ) async throws {
    tapped = query
    self.backend = backend
    self.waitForSettle = waitForSettle
  }

  func accessibilityScroll(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    direction: AccessibilityScrollDirection,
    waitForSettle: Bool
  ) async throws {
    scrolled = query
    scrolledDirection = direction
    self.backend = backend
    self.waitForSettle = waitForSettle
  }

  func accessibilitySetValue(
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    value: String,
    waitForSettle: Bool
  ) async throws {
    valueSetOn = query
    valueSet = value
    self.backend = backend
    self.waitForSettle = waitForSettle
  }

  func accessibilityDrag(
    from source: AccessibilityElementQuery,
    to destination: AccessibilityElementQuery,
    backend: UIAutomationBackend,
    options: DragOptions
  ) async throws {
    draggedFrom = source
    draggedTo = destination
    self.backend = backend
  }

  func accessibilityPerformCustomAction(
    named name: String,
    query: AccessibilityElementQuery,
    backend: UIAutomationBackend
  ) async throws {
    customActionOn = query
    customActionName = name
    self.backend = backend
  }
}

/// Asserts what the *handler* hands the executor: the action it dispatches to, the endpoints it
/// resolved, and the backend the request asked for. Losing the backend here is silent -- the action
/// still runs, served by whichever backend the executor defaults to.
@Suite
struct AccessibilityActionMethodHandlerTests {

  private func respond(
    _ mutate: (inout Idb_AccessibilityActionRequest) -> Void
  ) async throws -> RecordingAccessibilityActor {
    var request = Idb_AccessibilityActionRequest()
    mutate(&request)
    let executor = RecordingAccessibilityActor()
    _ = try await AccessibilityActionMethodHandler.respond(to: request, using: executor)
    return executor
  }

  @Test
  func tapReachesTheExecutor() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.marker = "GETTING STARTED"
      $0.tap = .init()
    }
    #expect(executor.tapped == .marker(value: "GETTING STARTED", key: .label, depth: 0))
    #expect(executor.backend == .guest)
  }

  @Test
  func scrollReachesTheExecutor() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.marker = "Notification Center"
      $0.scroll = .with { $0.direction = .down }
    }
    #expect(executor.scrolled == .marker(value: "Notification Center", key: .label, depth: 0))
    #expect(executor.scrolledDirection == .down)
    #expect(executor.backend == .guest)
  }

  /// A scroll with no target is the common invocation, and the one the frontmost query comes from.
  @Test
  func anUntargetedScrollReachesTheExecutorAsFrontmost() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.scroll = .with { $0.direction = .down }
    }
    #expect(executor.scrolled == .frontmost)
    #expect(executor.backend == .guest)
  }

  @Test
  func setValueReachesTheExecutor() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.marker = "Search"
      $0.setValue = .with { $0.value = "hello" }
    }
    #expect(executor.valueSetOn == .marker(value: "Search", key: .label, depth: 0))
    #expect(executor.valueSet == "hello")
    #expect(executor.backend == .guest)
  }

  @Test
  func customActionReachesTheExecutor() async throws {
    let executor = try await respond {
      $0.point = .with {
        $0.x = 10
        $0.y = 20
      }
      $0.customAction = .with { $0.name = "Increase quantity" }
    }
    #expect(executor.customActionOn == .point(CGPoint(x: 10, y: 20)))
    #expect(executor.customActionName == "Increase quantity")
    #expect(executor.backend == .accessibility)
  }

  @Test
  func dragReachesTheExecutor() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.point = .with { point in
        point.x = 10
        point.y = 20
      }
      $0.drag = .with { drag in
        drag.point = .with { point in
          point.x = 200
          point.y = 20
        }
      }
    }
    #expect(executor.draggedFrom == .point(CGPoint(x: 10, y: 20)))
    #expect(executor.draggedTo == .point(CGPoint(x: 200, y: 20)))
    #expect(executor.backend == .guest)
  }

  /// Wait selected a backend before the others could, through its own deprecated field. A client
  /// older than the request-level one still sends only this, so it has to keep working.
  @Test
  func waitCarriesItsOwnBackendToTheExecutor() async throws {
    let executor = try await respond {
      $0.marker = "Settings"
      $0.wait = .with {
        $0.backend = .axbridge
        $0.timeout = 10
        $0.pollInterval = 0.5
      }
    }
    #expect(executor.backend == .guest)
  }

  @Test
  func waitCarriesTheRequestLevelBackendToTheExecutor() async throws {
    let executor = try await respond {
      $0.backend = .axbridge
      $0.marker = "Settings"
      $0.wait = .with {
        $0.timeout = 10
        $0.pollInterval = 0.5
      }
    }
    #expect(executor.backend == .guest)
  }

  /// A request that names no backend is served by the executor's default, which is what an older
  /// client sends and what keeps its behaviour unchanged.
  @Test
  func anUnaskedBackendReachesTheExecutorAsTheDefault() async throws {
    let executor = try await respond {
      $0.marker = "General"
      $0.tap = .init()
    }
    #expect(executor.backend == .accessibility)
    #expect(executor.waitForSettle == false)
  }

  @Test
  func waitForSettleReachesTheExecutorForMarkerWriteActions() async throws {
    let tapExecutor = try await respond {
      $0.backend = .axbridge
      $0.marker = "Submit"
      $0.waitForSettle = true
      $0.tap = .init()
    }
    #expect(tapExecutor.waitForSettle == true)

    let scrollExecutor = try await respond {
      $0.backend = .axbridge
      $0.marker = "List"
      $0.waitForSettle = true
      $0.scroll = .with { $0.direction = .down }
    }
    #expect(scrollExecutor.waitForSettle == true)

    let setValueExecutor = try await respond {
      $0.backend = .axbridge
      $0.marker = "Search"
      $0.waitForSettle = true
      $0.setValue = .with { $0.value = "hello" }
    }
    #expect(setValueExecutor.waitForSettle == true)
  }

  @Test
  func waitForSettleIsRejectedForUnsupportedActionsAndNonMarkerTargets() async throws {
    let cases: [(inout Idb_AccessibilityActionRequest) -> Void] = [
      {
        $0.marker = "Settings"
        $0.waitForSettle = true
        $0.wait = .with {
          $0.timeout = 5
          $0.pollInterval = 0.5
        }
      },
      {
        $0.marker = "Source"
        $0.waitForSettle = true
        $0.drag = .with { $0.marker = "Destination" }
      },
      {
        $0.point = .with {
          $0.x = 10
          $0.y = 20
        }
        $0.waitForSettle = true
        $0.tap = .init()
      },
      {
        $0.waitForSettle = true
        $0.scroll = .with { $0.direction = .down }
      },
    ]
    for mutate in cases {
      do {
        _ = try await respond(mutate)
        Issue.record("expected invalidArgument for unsupported wait_for_settle request")
      } catch let error as RPCError {
        #expect(error.code == .invalidArgument)
      }
    }
  }
}

extension UIAutomationBackend {
  fileprivate static let guest = UIAutomationBackend(resolvedName: .axBridgeExclusive)
}
