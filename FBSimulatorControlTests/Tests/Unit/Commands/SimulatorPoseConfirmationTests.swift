/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBSimulatorControl
import Foundation
import Testing
import XCTest

/// Each read takes the next scripted orientation; the last one repeats.
private final class OrientationPoseDouble: PoseCommands {
  let displays: any DisplayCommands
  private var results: [Result<SimulatorDeviceOrientation, any Error>]
  private(set) var writes: [SimulatorDeviceOrientation] = []
  private(set) var reads = 0

  init(_ results: [Result<SimulatorDeviceOrientation, any Error>], displays: [SimulatorDisplayReport]) {
    self.results = results
    self.displays = DisplayCommandsDouble(displays.map { .success($0) })
  }

  func set(_ value: SimulatorDeviceOrientation) async throws {
    writes.append(value)
  }

  func current() async throws -> SimulatorDeviceOrientation {
    reads += 1
    return try (results.count > 1 ? results.removeFirst() : results[0]).get()
  }

  func reached(_ value: SimulatorDeviceOrientation, target: SimulatorDeviceOrientation) -> Bool { value == target }

  func pose(_ value: SimulatorDeviceOrientation) -> SimulatorPose { .orientation(value) }
}

final class SimulatorPoseConfirmationTests: XCTestCase {
  private let display = SimulatorDisplay(
    uniqueID: "inner", name: "inner", activity: .active, isPrimary: true, isIntegrated: true,
    bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), scale: 2, rotation: .upright)

  func testReachedPoseReturnsTheSettledConfiguration() async throws {
    let poses = OrientationPoseDouble([.success(.landscapeLeft), .success(.faceUp), .success(.portrait)], displays: [.displays([display])])
    let configuration = try await poses.set(.portrait, confirmingWithin: .seconds(1), interval: .milliseconds(1))
    XCTAssertEqual(configuration, SimulatorDisplayConfiguration(generation: 1, displays: [display], active: .identified(display), phase: .settled))
    XCTAssertEqual(poses.writes, [.portrait])
    XCTAssertEqual(poses.reads, 3)
  }

  func testUnreachedPoseReportsTheLastReading() async {
    let poses = OrientationPoseDouble([.success(.landscapeLeft), .success(.faceUp)], displays: [.displays([display])])
    do {
      _ = try await poses.set(.portrait, confirmingWithin: .milliseconds(20), interval: .milliseconds(1))
      XCTFail("Expected the pose not to be reached")
    } catch {
      XCTAssertEqual(
        error as? SimulatorPoseConfirmationError, .notReached(target: .orientation(.portrait), last: .orientation(.faceUp)))
    }
  }

  func testReachedPoseWithUnsettledDisplaysReturnsTheTransitioningConfiguration() async throws {
    let poses = OrientationPoseDouble([.success(.portrait)], displays: [.displays([display]), .transitioning(incoming: nil)])
    _ = try await poses.displays.settledConfiguration(within: .zero)
    let configuration = try await poses.set(.portrait, confirmingWithin: .milliseconds(20), interval: .milliseconds(1))
    XCTAssertEqual(configuration, SimulatorDisplayConfiguration(generation: 1, displays: [display], active: .identified(display), phase: .transitioning(incoming: nil)))
  }

  func testFailedReadIsThrown() async {
    let poses = OrientationPoseDouble([.failure(SimulatorCoreDeviceError.timedOut)], displays: [.displays([display])])
    do {
      _ = try await poses.set(.portrait, confirmingWithin: .seconds(1), interval: .milliseconds(1))
      XCTFail("Expected the read's failure")
    } catch {
      XCTAssertEqual(error as? SimulatorCoreDeviceError, .timedOut)
    }
  }

  func testNotReachedDescribesBothPoses() throws {
    let error = SimulatorPoseConfirmationError.notReached(
      target: .hinge(try SimulatorHingeAngle(degrees: 90)), last: .hinge(try SimulatorHingeAngle(degrees: 45)))
    XCTAssertEqual(error.errorDescription, "Simulator did not reach hinge at 90.0 degrees; last read hinge at 45.0 degrees")
  }
}

@Suite
struct SimulatorOrientationApplicationTests {
  @Test
  func innerDisplayAlreadyLaidOutIsApplied() async throws {
    let simulator = DroppingRotations(device: .portrait, laidOut: .portrait)
    let application = try await simulator.confirmApplied(.portrait)
    #expect(simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }

  @Test
  func innerDisplayCatchingUpWithinTheFollowTimeoutIsApplied() async throws {
    let simulator = DroppingRotations(device: .landscapeLeft, laidOut: .portrait, catchingUpAfterReads: 2)
    let application = try await simulator.confirmApplied(.landscapeLeft, followWithin: .seconds(2))
    #expect(simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }

  @Test
  func reportsWithNoActiveDisplayAreReadThrough() async throws {
    let simulator = DroppingRotations(device: .landscapeLeft, laidOut: .landscapeLeft, noActiveDisplayReads: 3)
    let application = try await simulator.confirmApplied(.landscapeLeft, followWithin: .seconds(2))
    #expect(simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }

  @Test(arguments: [SimulatorDeviceOrientation.landscapeLeft, .portrait])
  func droppedRotationIsNotAppliedWithoutRotating(target: SimulatorDeviceOrientation) async throws {
    let laidOut: SimulatorDeviceOrientation = target == .portrait ? .landscapeLeft : .portrait
    let simulator = DroppingRotations(device: target, laidOut: laidOut)
    let error = await #expect(throws: SimulatorPoseConfirmationError.self) {
      try await simulator.confirmApplied(target)
    }
    #expect(error == .notApplied(target: target, display: DroppingRotations.innerDisplay(laidOutFor: laidOut)))
    #expect(simulator.writes.isEmpty)
  }

  @Test
  func deadlineBeforeTheFollowTimeoutEndsTheWait() async throws {
    let simulator = DroppingRotations(device: .landscapeLeft, laidOut: .portrait)
    let started = ContinuousClock.now
    let error = await #expect(throws: SimulatorPoseConfirmationError.self) {
      try await simulator.confirmApplied(.landscapeLeft, within: .zero, followWithin: .seconds(30))
    }
    #expect(error == .notApplied(target: .landscapeLeft, display: DroppingRotations.innerDisplay(laidOutFor: .portrait)))
    #expect(ContinuousClock.now - started < .seconds(30))
  }

  @Test
  func coverDisplayFollowingTheApplicationIsUnobservable() async throws {
    let simulator = DroppingRotations(device: .landscapeLeft, laidOut: .portrait, displays: .duo(innerActive: false))
    let application = try await simulator.confirmApplied(.landscapeLeft)
    #expect(!simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }

  @Test(arguments: [true, false])
  func soleDisplayIsUnobservableWhateverItsPrimaryFlag(isPrimary: Bool) async throws {
    let simulator = DroppingRotations(device: .landscapeLeft, laidOut: .portrait, displays: .sole(isPrimary: isPrimary))
    let application = try await simulator.confirmApplied(.landscapeLeft)
    #expect(!simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }

  @Test(arguments: [SimulatorDeviceOrientation.faceUp, .faceDown, .unknown])
  func flatOrUnknownOrientationIsUnobservable(orientation: SimulatorDeviceOrientation) async throws {
    let simulator = DroppingRotations(device: orientation, laidOut: .portrait)
    let application = try await simulator.confirmApplied(orientation)
    #expect(!simulator.isApplied(application))
    #expect(simulator.writes.isEmpty)
  }
}

/// A simulator whose device reads back `device` while its inner display is laid out for `laidOut`, as after a dropped
/// rotation when the two differ. When `catchingUpAfterReads` is set, the display read with that number and every later
/// one find the inner display laid out for `device`.
// SAFETY: every mutable property is guarded by `lock`.
// patternlint-disable-next-line unchecked-sendable
private final class DroppingRotations: PoseCommands, DisplayCommands, @unchecked Sendable {
  enum Displays {
    /// An iPhone Duo's primary cover and its inner display, one of them active.
    case duo(innerActive: Bool)
    /// The only display, as on an ordinary iPhone, laid out tall.
    case sole(isPrimary: Bool)
  }

  let identities = DisplayIdentityCache()
  let configurationTracker = DisplayConfigurationTracker()
  private let lock = NSLock()
  private let layout: Displays
  private let device: SimulatorDeviceOrientation
  private var laidOut: SimulatorDeviceOrientation
  private var catchingUpAfterReads: Int?
  private var noActiveDisplayReads: Int
  private var recordedWrites: [SimulatorDeviceOrientation] = []

  init(
    device: SimulatorDeviceOrientation, laidOut: SimulatorDeviceOrientation, catchingUpAfterReads: Int? = nil,
    noActiveDisplayReads: Int = 0, displays: Displays = .duo(innerActive: true)
  ) {
    self.device = device
    self.laidOut = laidOut
    self.catchingUpAfterReads = catchingUpAfterReads
    self.noActiveDisplayReads = noActiveDisplayReads
    self.layout = displays
  }

  static func innerDisplay(
    laidOutFor orientation: SimulatorDeviceOrientation, activity: SimulatorDisplayActivity = .active
  ) -> SimulatorDisplay {
    let upright = orientation == .portrait || orientation == .portraitUpsideDown
    return SimulatorDisplay(
      uniqueID: "inner", name: "LCD-1", activity: activity, isPrimary: false, isIntegrated: true,
      bounds: CGRect(x: 0, y: 0, width: 2007, height: 2853), scale: 3, rotation: upright ? .clockwise : .upright)
  }

  static func coverDisplay(activity: SimulatorDisplayActivity) -> SimulatorDisplay {
    SimulatorDisplay(
      uniqueID: "cover", name: "LCD", activity: activity, isPrimary: true, isIntegrated: true,
      bounds: CGRect(x: 0, y: 0, width: 1398, height: 2034), scale: 3, rotation: .upright)
  }

  var writes: [SimulatorDeviceOrientation] { lock.withLock { recordedWrites } }

  var displays: any DisplayCommands { self }

  /// A short follow window keeps the stale cases fast; cases that read through several reports widen it
  func confirmApplied(
    _ orientation: SimulatorDeviceOrientation, within timeout: Duration = .seconds(5),
    followWithin followTimeout: Duration = .milliseconds(20)
  ) async throws -> SimulatorOrientationApplication {
    try await confirmApplied(orientation, by: .now + timeout, followWithin: followTimeout, interval: .milliseconds(1))
  }

  func isApplied(_ application: SimulatorOrientationApplication) -> Bool {
    switch application {
    case .applied: true
    case .unobservable: false
    }
  }

  func set(_ value: SimulatorDeviceOrientation) async throws {
    lock.withLock { recordedWrites.append(value) }
  }

  func current() async throws -> SimulatorDeviceOrientation { device }

  func reached(_ value: SimulatorDeviceOrientation, target: SimulatorDeviceOrientation) -> Bool { value == target }

  func pose(_ value: SimulatorDeviceOrientation) -> SimulatorPose { .orientation(value) }

  func report() async throws -> SimulatorDisplayReport {
    lock.withLock {
      if let reads = catchingUpAfterReads {
        catchingUpAfterReads = reads > 1 ? reads - 1 : nil
        if reads == 1 { laidOut = device }
      }
      switch layout {
      case let .sole(isPrimary):
        return .displays([
          SimulatorDisplay(
            uniqueID: "lcd", name: "LCD", activity: .active, isPrimary: isPrimary, isIntegrated: true,
            bounds: CGRect(x: 0, y: 0, width: 1179, height: 2556), scale: 3, rotation: .upright)
        ])
      case let .duo(innerActive):
        guard noActiveDisplayReads == 0 else {
          noActiveDisplayReads -= 1
          return .displays([Self.coverDisplay(activity: .inactive), Self.innerDisplay(laidOutFor: laidOut, activity: .inactive)])
        }
        return .displays([
          Self.coverDisplay(activity: innerActive ? .inactive : .active),
          Self.innerDisplay(laidOutFor: laidOut, activity: innerActive ? .active : .inactive),
        ])
      }
    }
  }

  func touchscreens() async throws -> [SimulatorTouchscreen] { [] }
}
