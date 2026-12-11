/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
internal import IDBConcurrency

/// USB HID keyboard/keypad usages on page 7, held only within one recipe.
public enum DeviceHIDKeyEvent: Sendable {
  case down(UInt32)
  case up(UInt32)
  case delay(TimeInterval)
}

struct DeviceHIDContactUpdate: Sendable {
  let contact: DeviceHIDContact
  var delay: TimeInterval
}

/// One complete keyboard recipe. No key remains held for a later request.
public struct DeviceHIDKeySequence: Sendable {
  public static let maximumEvents = 256
  let contacts: [DeviceHIDContactPlan]

  public init(_ events: [DeviceHIDKeyEvent]) throws {
    guard (2...Self.maximumEvents).contains(events.count),
      case .down = events[0], case .up = events[events.count - 1]
    else { throw DeviceHIDError.preparationFailed("A keyboard recipe must start with down and end with up, with at most 256 events") }
    var pressed: [UInt32] = []
    var updates: [DeviceHIDContactUpdate] = []
    var contacts: [DeviceHIDContactPlan] = []
    var duration: TimeInterval = 0
    for event in events {
      switch event {
      case let .down(usage):
        guard Self.supports(usage), !pressed.contains(usage) else {
          throw DeviceHIDError.preparationFailed("Keyboard down requires a supported, not already pressed USB HID usage")
        }
        pressed.append(usage)
        updates.append(DeviceHIDContactUpdate(contact: .keyboard(pressed), delay: 0))
      case let .up(usage):
        guard let index = pressed.firstIndex(of: usage) else {
          throw DeviceHIDError.preparationFailed("Keyboard up requires a matching down in this recipe")
        }
        pressed.remove(at: index)
        if pressed.isEmpty {
          guard let first = updates.first else { throw DeviceHIDError.unexpectedCompletion }
          contacts.append(DeviceHIDContactPlan(contact: first.contact, duration: first.delay, positions: [], keyUpdates: Array(updates.dropFirst())))
          updates.removeAll(keepingCapacity: true)
        } else {
          updates.append(DeviceHIDContactUpdate(contact: .keyboard(pressed), delay: 0))
        }
      case let .delay(delay):
        guard delay.isFinite, delay >= 0 else {
          throw DeviceHIDError.preparationFailed("Keyboard delays must be finite and nonnegative")
        }
        duration += delay
        if !updates.isEmpty {
          updates[updates.count - 1].delay += delay
        } else if !contacts.isEmpty {
          contacts[contacts.count - 1].pause += delay
        }
      }
    }
    guard pressed.isEmpty, duration.isFinite, duration < 5 else {
      throw DeviceHIDError.preparationFailed("Every keyboard down must be released, and combined holds and pauses must be less than five seconds")
    }
    self.contacts = contacts
  }

  static func supports(_ usage: UInt32) -> Bool {
    (0x04...0xA4).contains(usage) || (0xB0...0xDD).contains(usage) || (0xE0...0xE7).contains(usage)
  }

  private init(contacts: [DeviceHIDContactPlan]) {
    self.contacts = contacts
  }

  /// Uses US ANSI key positions; the caller selects the same layout on the device.
  public static func text(_ text: String, layout: String?) throws -> Self {
    guard let layout, layout.caseInsensitiveCompare("US") == .orderedSame else {
      throw DeviceHIDError.preparationFailed("Physical text requires --layout US; the device's active keyboard layout cannot be read")
    }
    if text.isEmpty { return Self(contacts: []) }
    var events: [DeviceHIDKeyEvent] = []
    for (offset, character) in text.enumerated() {
      guard let (usage, shift) = stroke(character) else {
        throw DeviceHIDError.preparationFailed("Physical US text cannot type the character at offset \(offset)")
      }
      guard events.count + (shift ? 4 : 2) <= maximumEvents else {
        throw DeviceHIDError.preparationFailed("Physical text exceeds the 256-event keyboard recipe bound")
      }
      if shift { events.append(.down(0xE1)) }
      events.append(.down(usage))
      events.append(.up(usage))
      if shift { events.append(.up(0xE1)) }
    }
    return try Self(events)
  }

  private static func stroke(_ character: Character) -> (UInt32, Bool)? {
    if let ascii = character.asciiValue {
      switch ascii {
      case 0x61...0x7A: return (UInt32(ascii - 0x61) + 0x04, false)
      case 0x41...0x5A: return (UInt32(ascii - 0x41) + 0x04, true)
      case 0x31...0x39: return (UInt32(ascii - 0x31) + 0x1E, false)
      default: break
      }
    }
    if let usage = unshifted[character] { return (usage, false) }
    if let usage = shifted[character] { return (usage, true) }
    return nil
  }

  private static let unshifted: [Character: UInt32] = [
    "0": 0x27, "\n": 0x28, "\t": 0x2B, " ": 0x2C, "-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30,
    "\\": 0x31, ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38,
  ]
  private static let shifted: [Character: UInt32] = [
    "!": 0x1E, "@": 0x1F, "#": 0x20, "$": 0x21, "%": 0x22, "^": 0x23, "&": 0x24, "*": 0x25,
    "(": 0x26, ")": 0x27, "_": 0x2D, "+": 0x2E, "{": 0x2F, "}": 0x30, "|": 0x31, ":": 0x33,
    "\"": 0x34, "~": 0x35, "<": 0x36, ">": 0x37, "?": 0x38,
  ]
}

struct DeviceHIDPreparedKeyboard: Sendable {
  let deviceIdentifier: UUID
  let sequence: DeviceHIDKeySequence
}

/// The transport serializes transitions. An attempted up is never replayed.
final class DeviceHIDKeyboardSender: Sendable {
  private let pressed = Atomic(wrappedValue: [UInt32]())

  func transition(to desired: [UInt32], send: (UInt32, Bool) throws -> Void) throws {
    let releases = pressed.sync { $0.reversed().filter { !desired.contains($0) } }
    var failures: [any Error] = []
    for usage in releases {
      pressed.sync { $0.removeAll { $0 == usage } }
      do { try send(usage, false) } catch { failures.append(error) }
    }
    if let first = failures.first {
      throw DeviceHIDError.cleanupFailed(cause: first, failures: Array(failures.dropFirst()))
    }
    for usage in desired {
      let admitted = pressed.sync { pressed in
        guard !pressed.contains(usage) else { return false }
        pressed.append(usage)
        return true
      }
      if admitted { try send(usage, true) }
    }
  }
}
