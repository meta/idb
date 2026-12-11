/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreGraphics
import Foundation

/// One single-finger contact in the coordinate space selected by liveTouch.
public enum DeviceHIDLiveEvent: Sendable {
  case down(x: Double, y: Double)
  case move(x: Double, y: Double)
  case up(x: Double, y: Double)
}

/// Coordinate policy for a live contact; expected pixels are a consistency check, not geometry authority.
public enum DeviceHIDLiveCoordinates: Sendable {
  case displayPoints
  case normalized(expectedPixels: CGSize)
}

struct DeviceHIDLivePreparation: Sendable {
  let deviceIdentifier: UUID
  let displaySnapshot: DeviceHIDDisplaySnapshot
  let normalize: @Sendable (CGPoint) throws -> CGPoint

  func using(_ coordinates: DeviceHIDLiveCoordinates) throws -> Self {
    guard case .normalized(let expected) = coordinates else { return self }
    let display = try displaySnapshot.primaryDisplay()
    let pixels = try displaySnapshot.orientedPixelSize()
    guard Self.matchesFrameAxis(expected.width, native: pixels.width),
      Self.matchesFrameAxis(expected.height, native: pixels.height)
    else { throw DeviceHIDError.preparationFailed("The viewer frame does not match the prepared oriented display") }
    // Edge clamping and parity rounding each bound error to one native pixel per
    // axis (1/pointScale points); this native-basis transform infers no padding side.
    return Self(deviceIdentifier: deviceIdentifier, displaySnapshot: displaySnapshot) { point in
      guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else {
        throw DeviceHIDError.liveProtocol("Normalized touch coordinates must be finite and in 0...1")
      }
      let x = min(point.x * pixels.width, pixels.width - 1) / display.pointScale
      let y = min(point.y * pixels.height, pixels.height - 1) / display.pointScale
      return try normalize(CGPoint(x: x, y: y))
    }
  }

  private static func matchesFrameAxis(_ expected: CGFloat, native: CGFloat) -> Bool {
    guard expected.isFinite, expected > 0, expected.rounded() == expected else { return false }
    return expected == native || (native.truncatingRemainder(dividingBy: 2) == 1 && expected == native + 1)
  }
}
