/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

// The `dtuhidd` wire models: `Encodable` payloads serialized by `XPCEncoder` into the XPC dictionaries
// `dtuhidd` decodes.

/**
 The plain-XPC envelope every `dtuhidd` message shares: a `messageType` discriminator, the
 `isBarrier` flag, the originating `featureIdentifier` (the looked-up service name), and a typed
 `payload`. Encoded to an `xpc_object_t` with `XPCEncoder`; the keys match `dtuhidd`'s `Codable`
 decode (`messageType` / `isBarrier` / `featureIdentifier` / `payload`).
 */
struct DTUHIDMessage<Payload: Encodable>: Encodable {
  let messageType: String
  let isBarrier: Bool
  let featureIdentifier: String
  let payload: Payload

  init(messageType: String, featureIdentifier: String, isBarrier: Bool = false, payload: Payload) {
    self.messageType = messageType
    self.isBarrier = isBarrier
    self.featureIdentifier = featureIdentifier
    self.payload = payload
  }
}

/// A single digitizer contact, as normalized top-left coordinates in `0...1`.
struct DigitizerPoint: Encodable {
  let x: Double
  let y: Double
}

/// The `IndigoDigitizerEvent` per-contact phase. Encoded as a `uint64` (its type drives the wire
/// type via `XPCEncoder`) — `dtuhidd`'s `Codable` decode rejects these as strings.
enum DigitizerEventType: UInt64, Encodable {
  case start = 0
  case position = 1
  case end = 2
}

/**
 The `dtuhidd` `IndigoDigitizerEvent` payload: one contact (`pointOne`) for single-finger touch, or
 two (`pointOne` + `pointTwo`) for pinch/two-finger gestures, plus the per-contact `eventType`.

 `pointTwo` is `nil` for single-finger touch — `XPCEncoder` omits the key entirely, matching the
 single-contact wire shape. `eventType` / `edge` / `target` ride as `uint64`.
 */
struct IndigoDigitizerEvent: Encodable {
  let pointOne: DigitizerPoint
  let pointTwo: DigitizerPoint?
  let eventType: DigitizerEventType
  let edge: UInt64
  let target: UInt64

  init(
    pointOne: DigitizerPoint,
    pointTwo: DigitizerPoint? = nil,
    eventType: DigitizerEventType,
    edge: UInt64 = 0,
    target: UInt64 = 0
  ) {
    self.pointOne = pointOne
    self.pointTwo = pointTwo
    self.eventType = eventType
    self.edge = edge
    self.target = target
  }
}

/// The `dtuhidd` `HIDButtonState`, shared by keyboard and hardware-button events. It is 1-based:
/// value `0` is rejected at decode (confirmed live — "Cannot initialize HIDButtonState from invalid
/// UInt8 value 0"), so these are `down = 1`, `up = 2`. Encodes as a `uint64`.
enum HIDButtonState: UInt64, Encodable {
  case down = 1
  case up = 2
}

/**
 The `dtuhidd` `IndigoKeyboardButtonEvent` payload: a USB HID keyboard `usageCode` (the same value
 the legacy path forwards) and its `state`. Both ride as `uint64`.
 */
struct IndigoKeyboardButtonEvent: Encodable {
  let usageCode: UInt64
  let state: HIDButtonState
}

/**
 The `dtuhidd` `IndigoButtonEvent` payload for a hardware button: the HID `usagePage` / `usageCode`
 identifying the button and its `state`. All ride as `uint64`.
 */
struct IndigoButtonEvent: Encodable {
  let usagePage: UInt64
  let usageCode: UInt64
  let state: HIDButtonState
}

/**
 The `dtuhidd` `ScrollPoint`: the per-event scroll delta on each axis. The Digital Crown reads `y`;
 `x` and `z` are part of the wire struct and are sent as zero.
 */
struct ScrollPoint: Encodable {
  let x: Double
  let y: Double
  let z: Double

  static func crown(_ delta: Double) -> ScrollPoint {
    ScrollPoint(x: 0, y: delta, z: 0)
  }
}

/**
 The phase of a scroll gesture, as `CoreDevice.ScrollPhase`: an `OptionSet` over `UInt16` on Apple's
 side, of which one member is sent at a time. `mayBegin` is `128`, not the `32` the ordering would
 suggest. Rides as a `uint64`, as the other `dtuhidd` integers do.
 */
enum ScrollPhase: UInt64, Encodable {
  case undefined = 0
  case began = 1
  case changed = 2
  case ended = 4
  case cancelled = 8
  case mayBegin = 128
}

/**
 The inertial phase of a scroll gesture, as `CoreDevice.ScrollMomentum`: an `OptionSet` over
 `UInt8`. Crown samples are not inertial and send `undefined`.
 */
enum ScrollMomentum: UInt64, Encodable {
  case undefined = 0
  case `continue` = 1
  case start = 2
  case end = 4
  case willBegin = 8
  case interrupted = 16
}

/**
 Which rotary control a scroll event drives, as `CoreDevice.ScrollTarget`, whose domain is `0` and
 `1`.
 */
enum ScrollTarget: UInt64, Encodable {
  case digitalCrown = 0
  case dial = 1
}

/**
 The `dtuhidd` `IndigoScrollEvent` payload, sent to the scroll service: a per-event `point` delta,
 the gesture `phase`, its `momentum` and the rotary `target` it drives. The keys are those of
 `CoreDevice.HIDScroll.send(point:phase:momentum:target:)`.
 */
struct IndigoScrollEvent: Encodable {
  let point: ScrollPoint
  let phase: ScrollPhase
  let momentum: ScrollMomentum
  let target: ScrollTarget

  init(point: ScrollPoint, phase: ScrollPhase, momentum: ScrollMomentum = .undefined, target: ScrollTarget) {
    self.point = point
    self.phase = phase
    self.momentum = momentum
    self.target = target
  }
}

/**
 The `dtuhidd` `IndigoVendorDefinedEvent` payload, sent to the vendor-defined service: a HID
 `usagePage` / `usage` pair identifying the control and an opaque `data` report the guest's
 virtual-machine provider decodes (the hinge slider and orientation picker controls).
 */
struct IndigoVendorDefinedEvent: Encodable {
  let usagePage: UInt16
  let usage: UInt16
  let version: UInt32
  let data: Data
}

// MARK: - Universal HID service

/**
 A message to the universal HID service (`com.apple.coredevice.feature.remote.universalhidservice`):
 the `isBarrier` flag and the request. Unlike the feature services it takes no `messageType` or
 `featureIdentifier`, and it drops a peer whose message does not decode.
 */
struct UniversalHIDMessage: Encodable {
  let isBarrier = false
  let payload: UniversalHIDRequest
}

/// The universal HID service's requests, keyed as Swift encodes an enum case with unlabelled
/// associated values: `{"<case>": {"_0": …, "_1": …}}`.
enum UniversalHIDRequest: Encodable {
  /// Creates a virtual HID service in the guest. The reply carries its `serviceID`.
  case createService(UniversalHIDServiceDescriptor)
  /// Sends one UniversalHID report to the service with `serviceID`.
  case send(report: Data, serviceID: UInt64)

  private enum CodingKeys: String, CodingKey {
    case createService
    case send
  }

  private enum ArgumentKeys: String, CodingKey {
    case first = "_0"
    case second = "_1"
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .createService(descriptor):
      var arguments = container.nestedContainer(keyedBy: ArgumentKeys.self, forKey: .createService)
      try arguments.encode(descriptor, forKey: .first)
    case let .send(report, serviceID):
      var arguments = container.nestedContainer(keyedBy: ArgumentKeys.self, forKey: .send)
      try arguments.encode(report, forKey: .first)
      try arguments.encode(serviceID, forKey: .second)
    }
  }
}

/// A property of a virtual HID service, as `CoreDevice.CodableValue` encodes one: a single key naming
/// its type.
indirect enum UniversalHIDPropertyValue: Encodable {
  case int(Int64)
  case uint(UInt64)
  case string(String)
  case bool(Bool)
  case array([UniversalHIDPropertyValue])
  case dictionary([String: UniversalHIDPropertyValue])

  private enum CodingKeys: String, CodingKey {
    case int, uint, string, bool, array, dictionary
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .int(value): try container.encode(value, forKey: .int)
    case let .uint(value): try container.encode(value, forKey: .uint)
    case let .string(value): try container.encode(value, forKey: .string)
    case let .bool(value): try container.encode(value, forKey: .bool)
    case let .array(value): try container.encode(value, forKey: .array)
    case let .dictionary(value): try container.encode(value, forKey: .dictionary)
    }
  }
}

/// A virtual HID service to create, as `CoreDevice.HIDServiceDescriptor` encodes one: the service's
/// IOHIDService properties under `_CoreDevice_codablePropertyStorage`.
struct UniversalHIDServiceDescriptor: Encodable {
  let properties: [String: UniversalHIDPropertyValue]

  private enum CodingKeys: String, CodingKey {
    case properties = "_CoreDevice_codablePropertyStorage"
  }

  /// A keyboard that backboardd attaches as an external hardware keyboard. Unlike the keyboard in
  /// `dtuhidd`'s default service pool, which it creates with its usage pairs cleared so that the
  /// guest treats it as a software keyboard, it declares the Generic Desktop / Keyboard usage.
  static func hardwareKeyboard(serviceID: UInt64) -> UniversalHIDServiceDescriptor {
    UniversalHIDServiceDescriptor(properties: [
      "_ServiceID": .uint(serviceID),
      "Product": .string("idb keyboard"),
      "Transport": .string("CoreDevice"),
      "DeviceTypeHint": .string("Keyboard"),
      "PrimaryUsagePage": .int(1),
      "PrimaryUsage": .int(6),
      "DeviceUsagePairs": .array([.dictionary(["DeviceUsagePage": .int(1), "DeviceUsage": .int(6)])]),
    ])
  }
}

/// The universal HID service's reply to `createService`.
struct UniversalHIDCreatedService: Decodable {
  let serviceID: UInt64
}

/**
 A UniversalHID keyboard report: report ID `1`, then one bit per pressed USB HID keyboard usage
 (page `0x07`), usage `n` at bit `8 + n`, modifiers (`0xE0`…`0xE7`) included, then a byte of keyboard
 state that is sent clear. 248 bits in all.
 */
struct UniversalHIDKeyboardReport {
  static let reportID: UInt8 = 1
  static let byteCount = 31
  /// From Keyboard a and A through Keyboard Right GUI; below are error codes, above is the state byte.
  static let usages: ClosedRange<UInt32> = 0x04...0xE7

  private(set) var bytes: [UInt8]

  init(keys: Set<UInt32> = []) {
    bytes = [UInt8](repeating: 0, count: Self.byteCount)
    bytes[0] = Self.reportID
    for key in keys {
      set(key, pressed: true)
    }
  }

  static func carries(_ usage: UInt32) -> Bool {
    usages.contains(usage)
  }

  /// Marks `usage` pressed or released. A usage the report does not carry is ignored.
  mutating func set(_ usage: UInt32, pressed: Bool) {
    guard Self.carries(usage) else { return }
    let bit = 8 + Int(usage)
    let mask = UInt8(1) << UInt8(bit % 8)
    if pressed {
      bytes[bit / 8] |= mask
    } else {
      bytes[bit / 8] &= ~mask
    }
  }

  var data: Data {
    Data(bytes)
  }
}
