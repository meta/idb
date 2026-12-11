/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreGraphics
import Foundation

/// Typed physical button identities, not lock-state or accessibility actions.
public enum DeviceHIDButton: Sendable {
  case home
  case volumeUp
  case volumeDown
}

enum DeviceHIDContact: Sendable {
  case touch(CGPoint, secondPoint: CGPoint? = nil)
  case button(DeviceHIDButton)
  case keyboard([UInt32])
}

struct DeviceHIDPreparedButton: Sendable {
  let deviceIdentifier: UUID
  let button: DeviceHIDButton
  let duration: TimeInterval?
}

enum DeviceHIDPreparedInput: Sendable {
  case touch(DeviceHIDPreparedTouch)
  case button(DeviceHIDPreparedButton)
  case keyboard(DeviceHIDPreparedKeyboard)

  var deviceIdentifier: UUID {
    switch self {
    case let .touch(value): value.start.deviceIdentifier
    case let .button(value): value.deviceIdentifier
    case let .keyboard(value): value.deviceIdentifier
    }
  }

  var displaySnapshot: DeviceHIDDisplaySnapshot? {
    switch self {
    case let .touch(value): value.start.displaySnapshot
    case .button, .keyboard: nil
    }
  }

  var contacts: [DeviceHIDContactPlan] {
    switch self {
    case let .touch(value):
      let first = DeviceHIDContactPlan(
        contact: .touch(value.start.point, secondPoint: value.start.secondPoint),
        duration: value.start.duration ?? 0, positions: value.positions, pause: value.pause)
      return [first] + value.subsequent
    case let .button(value):
      return [DeviceHIDContactPlan(contact: .button(value.button), duration: value.duration ?? 0, positions: [])]
    case let .keyboard(value):
      return value.sequence.contacts
    }
  }
}
