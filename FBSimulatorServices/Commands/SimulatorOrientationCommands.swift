/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBSimulatorControl
import Foundation

public struct SimulatorOrientationCommands {
  private let simulator: Simulator

  public init(simulator: Simulator) {
    self.simulator = simulator
  }

  /// Sets physical device orientation using the same landscape convention as `current()`.
  public func set(_ orientation: SimulatorDeviceOrientation) async throws {
    try await simulator.writeOrientation(orientation)
  }

  /// Sets physical device orientation, then waits for `current()` to read it back and for the displays to settle.
  /// Where the active display's interface always rotates with the device, as an iPhone Duo's inner display does, it
  /// then waits up to two seconds for the system to lay that interface out for the orientation and throws
  /// `SimulatorPoseConfirmationError.notApplied` if it has not. Elsewhere the foreground application chooses its
  /// interface orientation, so the result is `.unobservable`; follow `SimulatorDisplayCommands.configurations()` to see
  /// whether it rotates. One `timeout` covers the whole call.
  public func set(
    _ orientation: SimulatorDeviceOrientation, confirmingWithin timeout: Duration
  ) async throws
    -> SimulatorOrientationApplication
  {
    let deadline = ContinuousClock.now + timeout
    _ = try await set(orientation, confirmingWithin: timeout, interval: Self.interval)
    return try await confirmApplied(orientation, by: deadline, followWithin: Self.followTimeout, interval: Self.interval)
  }

  func confirmApplied(by deadline: ContinuousClock.Instant) async throws -> SimulatorOrientationApplication {
    try await confirmApplied(current(), by: deadline, followWithin: Self.followTimeout, interval: Self.interval)
  }

  private static let interval = Duration.milliseconds(100)

  /// SpringBoard lays the interface out about 30 ms after a pose change, and a rotation it drops stays dropped until the
  /// next pose change, so a longer wait would only delay the failure.
  private static let followTimeout = Duration.seconds(2)

  /// Rotates through the backend the simulator's motion capabilities select: vendor HID where the
  /// runtime reports device motion, Purple otherwise.
  public func set(_ orientation: SimulatorHIDDeviceOrientation, convention: SimulatorOrientationConvention) async throws {
    try await simulator.writeOrientation(orientation, convention: convention)
  }

  public func current() async throws -> SimulatorDeviceOrientation {
    switch try await MotionCapabilities.resolve(on: simulator).orientationReadBackend {
    case .legacyService:
      return try await SimulatorOrientationProtocol.read(on: simulator)
    case .guestMotionState:
      // A fresh guest client reads the motion provider's current state, including rotations made
      // outside this process.
      let output = try await simulator.runSimulatorFrameworkBridge(withService: "orientation", action: "get")
      return try Self.decodeMotionState(output)
    }
  }

  static func decodeMotionState(_ output: String) throws -> SimulatorDeviceOrientation {
    struct State: Decodable {
      let orientation: Int
    }
    let state = try JSONDecoder().decode(State.self, from: Data(output.utf8))
    return try SimulatorDeviceOrientation.motionState(state.orientation)
  }
}

extension SimulatorHingeCommands {
  /// Sets the hinge as `set(_:confirmingWithin:)` does, then confirms the device's current orientation on whichever
  /// display the change leaves active, as `SimulatorOrientationCommands.set(_:confirmingWithin:)` does after its write.
  /// One `timeout` covers the whole call.
  public func set(
    _ angle: SimulatorHingeAngle, confirmingAppliedWithin timeout: Duration
  ) async throws
    -> SimulatorOrientationApplication
  {
    let deadline = ContinuousClock.now + timeout
    _ = try await set(angle, confirmingWithin: timeout)
    return try await simulator.orientation.confirmApplied(by: deadline)
  }
}

extension SimulatorOrientationCommands: PoseCommands {
  package var displays: any DisplayCommands { simulator.displays }

  package func reached(_ value: SimulatorDeviceOrientation, target: SimulatorDeviceOrientation) -> Bool { value == target }

  package func pose(_ value: SimulatorDeviceOrientation) -> SimulatorPose { .orientation(value) }
}
