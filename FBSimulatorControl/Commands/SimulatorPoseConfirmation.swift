/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import Foundation

/// A physical pose of the simulated device that moves its displays.
public enum SimulatorPose: Equatable, Sendable, CustomStringConvertible {
  case hinge(SimulatorHingeAngle)
  case orientation(SimulatorDeviceOrientation)

  public var description: String {
    switch self {
    case let .hinge(angle): "hinge at \(angle.degrees) degrees"
    case let .orientation(orientation): "device orientation \(orientation.rawValue)"
    }
  }
}

/// Why a hinge or orientation change was not confirmed within its budget.
public enum SimulatorPoseConfirmationError: Error, LocalizedError, Equatable {
  case notReached(target: SimulatorPose, last: SimulatorPose)
  /// The device reached `target`, but `display`, whose interface always rotates with the device, was still laid out for
  /// another orientation when the wait for it to follow ended. A rotation the system drops stays dropped until the next
  /// pose change, so setting `target` again on the same simulator is unlikely to help.
  case notApplied(target: SimulatorDeviceOrientation, display: SimulatorDisplay)

  public var errorDescription: String? {
    switch self {
    case let .notReached(target, last): "Simulator did not reach \(target); last read \(last)"
    case let .notApplied(target, display):
      "Display \(display.name) was still laid out \(Int(display.size.width))x\(Int(display.size.height)) for another "
        + "orientation after the device reached \(target.rawValue)"
    }
  }
}

/// What confirming a device orientation could observe of the system's interface.
public enum SimulatorOrientationApplication: Sendable {
  /// The active display's interface always rotates with the device, and the system has laid it out for the
  /// orientation.
  case applied(SimulatorDisplayConfiguration)
  /// The interface cannot show whether the system applied the orientation: the active display's interface follows
  /// the foreground application, the active display cannot be identified, the displays have not settled, or the
  /// orientation is flat or unknown.
  case unobservable(SimulatorDisplayConfiguration)

  public var configuration: SimulatorDisplayConfiguration {
    switch self {
    case let .applied(configuration), let .unobservable(configuration): configuration
    }
  }
}

/// A pose that can be written and read back, so that a change to it can be confirmed.
package protocol PoseCommands {
  associatedtype Value

  var displays: any DisplayCommands { get }

  func set(_ value: Value) async throws

  func current() async throws -> Value

  func reached(_ value: Value, target: Value) -> Bool

  func pose(_ value: Value) -> SimulatorPose
}

extension PoseCommands {

  /// Sets `target`, then reads the pose until it is reached and waits for the displays to settle, all within
  /// `timeout`. The configuration is `.transitioning` when the displays outlast the budget.
  package func set(
    _ target: Value, confirmingWithin timeout: Duration, interval: Duration
  ) async throws -> SimulatorDisplayConfiguration {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    try await set(target)
    while true {
      let value = try await current()
      if reached(value, target: target) { break }
      guard clock.now < deadline else { throw SimulatorPoseConfirmationError.notReached(target: pose(target), last: pose(value)) }
      try await Task.sleep(for: interval)
    }
    return try await displays.settledConfiguration(within: max(deadline - clock.now, .zero))
  }
}

extension PoseCommands where Value == SimulatorDeviceOrientation {

  /// Where the active display's interface always rotates with the device, confirms that the system has laid it out for
  /// `orientation`, which the device must already have reached. Throws `SimulatorPoseConfirmationError.notApplied` when
  /// the interface has not followed within `followTimeout`, or by `deadline` when that comes first.
  package func confirmApplied(
    _ orientation: SimulatorDeviceOrientation, by deadline: ContinuousClock.Instant, followWithin followTimeout: Duration,
    interval: Duration
  ) async throws -> SimulatorOrientationApplication {
    guard let wide = orientation.innerDisplayIsWide else {
      return .unobservable(try await displays.settledConfiguration(within: remaining(until: deadline)))
    }
    switch try await layout(wide: wide, by: deadline, followWithin: followTimeout, interval: interval) {
    case let .laidOut(configuration): return .applied(configuration)
    case let .unobservable(configuration): return .unobservable(configuration)
    case let .stale(display): throw SimulatorPoseConfirmationError.notApplied(target: orientation, display: display)
    }
  }

  private func layout(
    wide: Bool, by deadline: ContinuousClock.Instant, followWithin followTimeout: Duration, interval: Duration
  ) async throws -> InnerDisplayLayout {
    let followDeadline = min(ContinuousClock.now + followTimeout, deadline)
    while true {
      let configuration = try await displays.settledConfiguration(within: remaining(until: deadline))
      switch configuration.alwaysRotatingDisplay {
      case let .display(display) where display.isLaidOut(wide: wide):
        return .laidOut(configuration)
      case let .display(display):
        guard ContinuousClock.now < followDeadline else { return .stale(display) }
      case .pending:
        guard ContinuousClock.now < followDeadline else { return .unobservable(configuration) }
      case .unobservable:
        return .unobservable(configuration)
      }
      try await Task.sleep(for: interval)
    }
  }
}

private func remaining(until deadline: ContinuousClock.Instant) -> Duration {
  max(deadline - ContinuousClock.now, .zero)
}

private enum InnerDisplayLayout {
  case laidOut(SimulatorDisplayConfiguration)
  case unobservable(SimulatorDisplayConfiguration)
  case stale(SimulatorDisplay)
}

private enum AlwaysRotatingDisplay {
  case display(SimulatorDisplay)
  /// No display is active, or several are, as during a hinge change.
  case pending
  case unobservable
}

extension SimulatorDisplayConfiguration {
  /// The settled active display when it is an iPhone Duo's inner display. SpringBoard rotates every application on it
  /// with the device, so its layout shows whether the system applied a device orientation, which a display following
  /// the foreground application cannot.
  fileprivate var alwaysRotatingDisplay: AlwaysRotatingDisplay {
    guard case .settled = phase, hasCoverAndInnerDisplays else { return .unobservable }
    switch active {
    case let .identified(display) where display.isIntegrated && !display.isPrimary: return .display(display)
    case .identified, .unidentified, .unknown: return .unobservable
    case .unresolved: return .pending
    }
  }

  /// Whether exactly one integrated display, an iPhone Duo's cover, is primary beside at least one that is not. A sole
  /// display, as on an ordinary iPhone, follows the foreground application whatever its `isPrimary` says.
  private var hasCoverAndInnerDisplays: Bool {
    let integrated = displays.filter(\.isIntegrated)
    return integrated.count > 1 && integrated.count(where: \.isPrimary) == 1
  }
}

extension SimulatorDisplay {
  fileprivate func isLaidOut(wide: Bool) -> Bool {
    wide ? size.width > size.height : size.height > size.width
  }
}

extension SimulatorDeviceOrientation {
  /// Whether an iPhone Duo's inner display is wider than tall once the system applies this orientation, or nil for a
  /// flat or unknown orientation, which sets no interface orientation. The inner display sits a quarter turn from the
  /// device, so it is wide when the device is upright.
  fileprivate var innerDisplayIsWide: Bool? {
    switch self {
    case .portrait, .portraitUpsideDown: true
    case .landscapeLeft, .landscapeRight: false
    case .unknown, .faceUp, .faceDown: nil
    }
  }
}
