/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import Foundation
import XPC
import os

/**
 A hardware keyboard attached to the guest through `dtuhidd`'s universal HID service.

 The digitizer service's `IndigoKeyboardButtonEvent`s come from the keyboard in `dtuhidd`'s default
 service pool, which `dtuhidd` creates as a software keyboard (usage pairs cleared), so backboardd
 attaches no hardware keyboard. Apps still receive those keys, but Full Keyboard Access only takes
 commands from a hardware keyboard: Tab, its chords and its shortcut recorder never see them. This
 transport creates a keyboard that declares the keyboard usage, as Device Hub's "Simulate Hardware
 Keyboard" does, and sends its keys as UniversalHID keyboard reports.

 The guest keeps the keyboard only while this connection lives, so it is detached by `disconnect()`
 and when `dtuhidd` drops the connection; the next key after a drop attaches it again.
 */
actor SimulatorKeyboardHIDTransport {

  static let serviceName = "com.apple.coredevice.feature.remote.universalhidservice"
  /// The keyboard service ID after the default pool's own keyboard, `0x200`.
  static let serviceID: UInt64 = 0x201

  private let channel: SimulatorXPCChannel
  private let sleeper: any DTUHIDSleeper
  private let interruptionCount = OSAllocatedUnfairLock(initialState: 0)
  /// The interruption count when the keyboard was attached, while it is.
  private var attachedAt: Int?
  /// The attach in flight, and the interruption count it attaches for.
  private var attaching: (generation: Int, task: Task<Void, any Error>)?
  /// The sequence number of the last report written.
  private var lastSequence: Int?
  /// Reports written, and how many of them a flush has allowed time for. Counts rather than a flag, since a
  /// send can run while a flush sleeps.
  private var written = 0
  private var drained = 0

  static func connect(using connector: SimulatorXPCConnector) throws -> SimulatorKeyboardHIDTransport {
    do {
      return SimulatorKeyboardHIDTransport(
        channel: SimulatorXPCChannel(
          connection: try connector.connect(serviceName),
          queue: DispatchQueue(label: "com.facebook.FBSimulatorControl.dtuhid.keyboard")))
    } catch let error as SimulatorXPCConnectionError {
      throw SimulatorHIDError(dtuhidConnection: error)
    }
  }

  init(channel: SimulatorXPCChannel, sleeper: any DTUHIDSleeper = TaskSleeper()) {
    self.channel = channel
    self.sleeper = sleeper
    channel.activate { [weak self] event in
      self?.observe(event)
    }
  }

  nonisolated func observe(_ event: SimulatorXPCEvent) {
    guard case .interrupted = event else { return }
    interruptionCount.withLock { $0 += 1 }
  }

  /// How many times `dtuhidd` has dropped this connection, and with it the keyboard.
  nonisolated var interruptions: Int {
    interruptionCount.withLock { $0 }
  }

  /// Holds exactly `keys` down, attaching the keyboard first if it is not attached. `dtuhidd` holds
  /// reports for a keyboard until the guest has opened it, so the first key is not lost.
  ///
  /// `sequence` orders the reports: sends that race through the actor's suspension at the attach can resume
  /// in either order, and since each report is the whole state of the keyboard, one older than a report
  /// already written is dropped rather than written after it.
  func send(keys: Set<UInt32>, sequence: Int) async throws {
    try await attachIfNeeded()
    if let lastSequence, sequence <= lastSequence { return }
    lastSequence = sequence
    try send(.send(report: UniversalHIDKeyboardReport(keys: keys).data, serviceID: Self.serviceID))
    written += 1
    await channel.sendBarrier()
  }

  /// Allows time for the keys sent before this call to reach the guest; returns at once when there are none.
  func flush() async throws {
    let generation = written
    guard generation > drained else { return }
    try await sleeper.sleep(for: DTUHIDTiming.drain)
    drained = max(drained, generation)
  }

  nonisolated func disconnect() {
    channel.cancel()
  }

  /// One attach per interruption: the actor is re-entered while `dtuhidd` answers, and a send that arrives
  /// meanwhile waits for that attach rather than asking for a second keyboard. A failed attach is not
  /// remembered, so the next send tries again. The attach is bounded by the request's own timeout.
  private func attachIfNeeded() async throws {
    let generation = interruptions
    guard attachedAt != generation else { return }
    if let attaching, attaching.generation == generation {
      return try await attaching.task.value
    }
    let task = Task { try await self.createKeyboard() }
    attaching = (generation, task)
    defer {
      if attaching?.generation == generation {
        attaching = nil
      }
    }
    try await task.value
    attachedAt = generation
  }

  private nonisolated func createKeyboard() async throws {
    let serviceID = try await createKeyboardService()
    guard serviceID == Self.serviceID else {
      throw SimulatorHIDError.dtuhidKeyboardNotAttached(detail: "dtuhidd created service \(serviceID), not \(Self.serviceID)")
    }
  }

  /// Asks `dtuhidd` for the keyboard and returns the service ID it created.
  private nonisolated func createKeyboardService() async throws -> UInt64 {
    let reply: xpc_object_t
    do {
      reply = try await channel.request(
        try XPCEncoder().encode(UniversalHIDMessage(payload: .createService(.hardwareKeyboard(serviceID: Self.serviceID)))),
        timeout: DTUHIDTiming.livenessTimeout)
    } catch SimulatorXPCError.invalidated {
      throw SimulatorHIDError.dtuhidConnectionInvalidated(name: Self.serviceName)
    } catch {
      throw SimulatorHIDError.dtuhidKeyboardNotAttached(detail: "\(error)")
    }
    do {
      return try XPCDecoder().decode(UniversalHIDCreatedService.self, from: reply).serviceID
    } catch {
      throw SimulatorHIDError.dtuhidKeyboardNotAttached(detail: "the reply carried no service ID: \(error)")
    }
  }

  private func send(_ request: UniversalHIDRequest) throws {
    do {
      try channel.send(try encode(request))
    } catch SimulatorXPCError.invalidated {
      throw SimulatorHIDError.dtuhidConnectionInvalidated(name: Self.serviceName)
    }
  }

  private func encode(_ request: UniversalHIDRequest) throws -> xpc_object_t {
    try XPCEncoder().encode(UniversalHIDMessage(payload: request))
  }
}

/**
 Decides, key by key, which keys come from the hardware keyboard, and holds that keyboard while any
 might.

 Only Tab and what is pressed while Tab is held go to the hardware keyboard, together with the
 modifiers already down when Tab went down (so Shift+Tab is a chord there too). A key pressed during the
 chord stays there until it is released; a key pressed after Tab is released does not join it. Those are the keys Full
 Keyboard Access takes its commands from that apps do not act on themselves. Every other key stays on
 the digitizer service's software keyboard: apps act on those directly, and on the hardware keyboard
 Full Keyboard Access would claim the arrows and Space as commands of its own.

 Only while Full Keyboard Access is on, since attaching a hardware keyboard also hides the software
 keyboard, which every other caller expects to stay up. The keyboard is detached as soon as Full
 Keyboard Access is seen to be off. The setting is read only when the answer can change where a key goes:
 for Tab going down, during a chord, and while the hardware keyboard is attached. Text typed with no
 hardware keyboard reads nothing.
 */
final class SimulatorHardwareKeyboard: Sendable {
  typealias Connect = @Sendable () throws -> SimulatorKeyboardHIDTransport

  /// Where a key goes when it goes to the hardware keyboard; see `route(direction:usage:)`.
  struct Route {
    let keyboard: SimulatorKeyboardHIDTransport
    let reports: [Set<UInt32>]
    let firstSequence: Int
    let alsoSoftware: Bool
  }

  static let tab: UInt32 = 0x2B
  static let modifiers: ClosedRange<UInt32> = 0xE0...0xE7

  private struct State {
    var keyboard: SimulatorKeyboardHIDTransport?
    /// Modifiers held on the software keyboard.
    var softwareModifiers: Set<UInt32> = []
    /// Keys pressed on the hardware keyboard: Tab and what was pressed while it was held.
    var pressed: Set<UInt32> = []
    /// The software keyboard's modifiers when the chord began, held on the hardware keyboard with it.
    var mirrored: Set<UInt32> = []
    /// The sequence number of the next report, which orders the keyboard's writes.
    var sequence = 0
  }

  private let isWanted: @Sendable () -> Bool
  private let connect: Connect
  private let state = OSAllocatedUnfairLock(initialState: State())

  init(isWanted: @escaping @Sendable () -> Bool, connect: @escaping Connect) {
    self.isWanted = isWanted
    self.connect = connect
  }

  /// A hardware keyboard for `simulator`, wanted while its Full Keyboard Access setting is on.
  convenience init(simulator: Simulator) {
    let dataDirectory = simulator.dataDirectory
    let connector = simulator.xpc
    self.init(
      isWanted: { SimulatorFullKeyboardAccessPreference.isEnabled(dataDirectory: dataDirectory) },
      connect: { try SimulatorKeyboardHIDTransport.connect(using: connector) })
  }

  /// Where `usage` moving in `direction` goes: the hardware keyboard and the sets of keys it should
  /// hold, in order, or `nil` for the digitizer service's software keyboard. Mirrored modifiers go down
  /// before the chord's first key and come up after its last, as a person's fingers would; one released
  /// during the chord comes up on both keyboards (`alsoSoftware`). Report `i` carries sequence number
  /// `firstSequence + i`, for `SimulatorKeyboardHIDTransport.send(keys:sequence:)`.
  ///
  /// A keyboard that cannot connect detaches the router, as must a send to the returned keyboard that
  /// fails, so that no later key is routed to a chord that never reached the guest.
  func route(direction: SimulatorHIDDirection, usage: UInt32) throws -> Route? {
    let consults = (direction == .down && usage == Self.tab) || state.withLock { $0.keyboard != nil || !$0.pressed.isEmpty }
    let wanted = consults && isWanted()
    if consults && !wanted {
      disconnect()
    }
    let routed: (reports: [Set<UInt32>], firstSequence: Int, alsoSoftware: Bool)? = state.withLock { state in
      var alsoSoftware = false
      let reports: [Set<UInt32>]? = {
        switch direction {
        case .down:
          guard wanted, UniversalHIDKeyboardReport.carries(usage), usage == Self.tab || state.pressed.contains(Self.tab) else {
            if Self.modifiers.contains(usage) { state.softwareModifiers.insert(usage) }
            return nil
          }
          let starts = state.pressed.isEmpty
          if starts { state.mirrored = state.softwareModifiers }
          state.pressed.insert(usage)
          let held = state.pressed.union(state.mirrored)
          return starts && !state.mirrored.isEmpty ? [state.mirrored, held] : [held]
        case .up:
          if wanted, !state.pressed.isEmpty, !state.pressed.contains(usage), state.mirrored.contains(usage) {
            state.mirrored.remove(usage)
            state.softwareModifiers.remove(usage)
            alsoSoftware = true
            return [state.pressed.union(state.mirrored)]
          }
          guard wanted, state.pressed.contains(usage) else {
            state.softwareModifiers.remove(usage)
            return nil
          }
          state.pressed.remove(usage)
          guard state.pressed.isEmpty else { return [state.pressed.union(state.mirrored)] }
          defer { state.mirrored = [] }
          return state.mirrored.isEmpty ? [[]] : [state.mirrored, []]
        }
      }()
      guard let reports else { return nil }
      defer { state.sequence += reports.count }
      return (reports, state.sequence, alsoSoftware)
    }
    guard let routed else { return nil }
    do {
      return Route(keyboard: try keyboard(), reports: routed.reports, firstSequence: routed.firstSequence, alsoSoftware: routed.alsoSoftware)
    } catch {
      disconnect()
      throw error
    }
  }

  /// Connects outside the lock; a caller that loses a race to connect keeps the winner's keyboard and
  /// closes its own, so exactly one is ever attached.
  private func keyboard() throws -> SimulatorKeyboardHIDTransport {
    if let keyboard = state.withLock({ $0.keyboard }) {
      return keyboard
    }
    let connected = try connect()
    let (kept, spare) = state.withLock { state -> (SimulatorKeyboardHIDTransport, SimulatorKeyboardHIDTransport?) in
      guard let existing = state.keyboard else {
        state.keyboard = connected
        return (connected, nil)
      }
      return (existing, connected)
    }
    spare?.disconnect()
    return kept
  }

  func flush() async throws {
    try await state.withLock { $0.keyboard }?.flush()
  }

  /// Detaches the keyboard, and with it every key it held.
  func disconnect() {
    state.withLock { state in
      defer {
        state.keyboard = nil
        state.pressed = []
        state.mirrored = []
      }
      return state.keyboard
    }?.disconnect()
  }
}

/// The guest's Full Keyboard Access preference, as its accessibility preferences record it.
package enum SimulatorFullKeyboardAccessPreference {
  package static func isEnabled(dataDirectory: String?) -> Bool {
    guard let dataDirectory else { return false }
    let url = URL(fileURLWithPath: dataDirectory).appendingPathComponent("Library/Preferences/com.apple.Accessibility.plist")
    return NSDictionary(contentsOf: url)?["FullKeyboardAccessEnabled"] as? Bool ?? false
  }
}
