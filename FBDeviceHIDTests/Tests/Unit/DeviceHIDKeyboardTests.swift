/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBDeviceHID
import Foundation
import IDBConcurrency
import Testing

@Suite("Physical keyboard recipes and release ownership")
struct DeviceHIDKeyboardTests {
  private static func keys(_ contact: DeviceHIDContact) -> [UInt32] {
    if case let .keyboard(keys) = contact { return keys }
    Issue.record("Expected a keyboard contact")
    return []
  }

  @Test func preservesChordOrderAndInterKeyPause() throws {
    let sequence = try DeviceHIDKeySequence([.down(0xE1), .down(4), .delay(0.25), .up(4), .up(0xE1), .delay(0.1), .down(5), .up(5)])
    let first = try #require(sequence.contacts.first)
    #expect(Self.keys(first.contact) == [0xE1])
    #expect(first.keyUpdates.map { Self.keys($0.contact) } == [[0xE1, 4], [0xE1]])
    #expect(first.keyUpdates.map(\.delay) == [0.25, 0])
    #expect(first.pause == 0.1)
    #expect(sequence.contacts.count == 2)
    #expect(Self.keys(sequence.contacts[1].contact) == [5])
  }

  @Test(arguments: [
    [] as [DeviceHIDKeyEvent], [.up(4), .down(4)], [.down(4), .up(5)], [.down(4), .down(4), .up(4)],
    [.down(4), .down(5), .up(4)], [.down(0), .up(0)], [.down(0xA5), .up(0xA5)],
    [.down(0xE8), .up(0xE8)], [.down(UInt32.max), .up(UInt32.max)],
    [.down(4), .delay(-1), .up(4)], [.down(4), .delay(.nan), .up(4)], [.down(4), .delay(.infinity), .up(4)],
    [.delay(0), .down(4), .up(4)], [.down(4), .up(4), .delay(0)],
    [.down(4), .delay(3), .up(4), .delay(2), .down(5), .up(5)],
  ])
  func malformedRecipesFailBeforeNativeInput(_ events: [DeviceHIDKeyEvent]) {
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence(events) }
  }

  @Test func boundsTheEntireSequence() throws {
    let full = (0..<128).flatMap { _ in [DeviceHIDKeyEvent.down(4), .up(4)] }
    #expect(try DeviceHIDKeySequence(full).contacts.count == 128)
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence(full + [.down(5), .up(5)]) }
  }

  @Test func textUsesShiftedUSUsagesAndRejectsUnrepresentableSuffix() throws {
    let sequence = try DeviceHIDKeySequence.text("aA!0 \n", layout: "US")
    #expect(sequence.contacts.map { Self.keys($0.contact) } == [[4], [0xE1], [0xE1], [0x27], [0x2C], [0x28]])
    #expect(sequence.contacts[1].keyUpdates.map { Self.keys($0.contact) } == [[0xE1, 4], [0xE1]])
    #expect(sequence.contacts[2].keyUpdates.map { Self.keys($0.contact) } == [[0xE1, 0x1E], [0xE1]])
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("valid prefix🙂", layout: "US") }
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("é", layout: "US") }
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("text", layout: nil) }
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text("text", layout: "French") }
    #expect(try DeviceHIDKeySequence.text("", layout: "US").contacts.isEmpty)
    #expect(throws: DeviceHIDError.self) { try DeviceHIDKeySequence.text(String(repeating: "A", count: 65), layout: "US") }
  }

  @Test func sendsOnlyChangedUsagesAndReleasesInReverseOrder() throws {
    let sender = DeviceHIDKeyboardSender()
    var calls: [String] = []
    let send: (UInt32, Bool) throws -> Void = { calls.append("\($0):\($1)") }
    try sender.transition(to: [0xE1], send: send)
    try sender.transition(to: [0xE1, 4], send: send)
    try sender.transition(to: [0xE1], send: send)
    try sender.transition(to: [0xE1, 5], send: send)
    try sender.transition(to: [], send: send)
    try sender.transition(to: [], send: send)
    #expect(calls == ["225:true", "4:true", "4:false", "5:true", "5:false", "225:false"])
  }

  @Test func thrownDownStillGetsOneMatchingUp() throws {
    let sender = DeviceHIDKeyboardSender()
    var calls: [String] = []
    #expect(throws: DeviceHIDTestError.self) {
      try sender.transition(to: [4]) { usage, down in
        calls.append("\(usage):\(down)")
        throw DeviceHIDTestError.nativeFailure
      }
    }
    try sender.transition(to: []) { usage, down in calls.append("\(usage):\(down)") }
    #expect(calls == ["4:true", "4:false"])
  }

  @Test func uncertainUpIsNotReplayedAndOtherKeysAreReleased() throws {
    let sender = DeviceHIDKeyboardSender()
    var calls: [String] = []
    try sender.transition(to: [0xE1, 4]) { usage, down in calls.append("\(usage):\(down)") }
    #expect(throws: DeviceHIDError.self) {
      try sender.transition(to: []) { usage, down in
        calls.append("\(usage):\(down)")
        if usage == 4 { throw DeviceHIDTestError.nativeFailure }
      }
    }
    try sender.transition(to: []) { usage, down in calls.append("\(usage):\(down)") }
    #expect(calls == ["225:true", "4:true", "4:false", "225:false"])
  }

  @Test func operationSendsChordUnderOneAssertionAndBarrier() async throws {
    let fixture = DeviceHIDFixture()
    let sequence = try DeviceHIDKeySequence([.down(0xE1), .down(4), .up(4), .up(0xE1), .down(5), .up(5)])
    let operation = DeviceHIDOperation(
      transport: fixture.transport, input: .keyboard(DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence)), quarantine: {})
    let outcome = await operation.run()
    try outcome.get()
    #expect(fixture.state.sync { $0.keys } == [[0xE1], [0xE1, 4], [0xE1], [0xE1], [5], [5]])
    #expect(fixture.events.count("start") == 2)
    #expect(fixture.events.count("position") == 2)
    #expect(fixture.events.count("end") == 2)
    #expect(fixture.events.count("acquire") == 1)
    #expect(fixture.events.count("barrier") == 1)
    #expect(fixture.events.count("releaseReturned") == 1)
  }

  @Test func cancellationReleasesOnlyTheAdmittedChord() async throws {
    let fixture = DeviceHIDFixture(block: "position")
    defer { fixture.gate.open() }
    let sequence = try DeviceHIDKeySequence([.down(0xE1), .down(4), .up(4), .up(0xE1), .down(5), .up(5)])
    let operation = DeviceHIDOperation(
      transport: fixture.transport, input: .keyboard(DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence)), quarantine: {})
    let task = Task { await operation.run() }
    try await fixture.events.waitFor("position")
    operation.cancel()
    #expect(fixture.events.count("end") == 0)
    #expect(fixture.events.count("release") == 0)
    fixture.gate.open()
    let outcome = await task.value
    #expect(outcome.error is CancellationError)
    #expect(!outcome.uncertain)
    #expect(fixture.state.sync { $0.keys } == [[0xE1], [0xE1, 4], [0xE1, 4]])
    #expect(fixture.events.count("end") == 1)
    #expect(fixture.events.count("barrier") == 1)
    #expect(fixture.events.count("releaseReturned") == 1)
  }

  @Test func cancellationAndThrowingUpUseTheComposedNativeReleasePath() async throws {
    let fixture = DeviceHIDFixture()
    let base = fixture.transport
    let sender = DeviceHIDKeyboardSender()
    let calls = Atomic(wrappedValue: [String]())
    let gate = DeviceHIDTestGate()
    defer { gate.open() }
    let transport = DeviceHIDTransport(
      acquire: base.acquire, makeCapability: base.makeCapability, observeDisplays: base.observeDisplays,
      send: { phase, contact in
        guard case let .keyboard(keys) = contact else { throw DeviceHIDTestError.nativeFailure }
        try sender.transition(to: phase == .end ? [] : keys) { usage, down in
          calls.sync { $0.append("\(usage):\(down)") }
          if usage == 4, down {
            fixture.events.record("keyDownBlocked")
            gate.wait()
          }
          if usage == 4, !down { throw DeviceHIDTestError.nativeFailure }
        }
      },
      barrier: base.barrier, discard: base.discard)
    let sequence = try DeviceHIDKeySequence([.down(0xE1), .down(4), .up(4), .up(0xE1), .down(5), .up(5)])
    let operation = DeviceHIDOperation(
      transport: transport, input: .keyboard(DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence)),
      quarantine: { fixture.state.sync { $0.quarantined = true } })
    let task = Task { await operation.run() }
    try await fixture.events.waitFor("keyDownBlocked")
    operation.cancel()
    #expect(calls.sync { $0 } == ["225:true", "4:true"])
    gate.open()
    let outcome = await task.value
    #expect(outcome.uncertain)
    #expect(fixture.state.sync { $0.quarantined })
    #expect(calls.sync { $0 } == ["225:true", "4:true", "4:false", "225:false"])
    #expect(fixture.events.count("barrier") == 1)
    #expect(fixture.events.count("releaseReturned") == 1)
  }

  @Test(arguments: ["start", "position", "end", "barrier"])
  func nativeFailuresQuarantineWithoutReplaying(_ phase: String) async throws {
    let fixture = DeviceHIDFixture(fail: phase)
    let sequence = try DeviceHIDKeySequence([.down(0xE1), .down(4), .up(4), .up(0xE1)])
    let operation = DeviceHIDOperation(
      transport: fixture.transport, input: .keyboard(DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence)),
      quarantine: { fixture.state.sync { $0.quarantined = true } })
    let outcome = await operation.run()
    #expect(outcome.error != nil)
    #expect(outcome.uncertain)
    #expect(fixture.state.sync { $0.quarantined })
    #expect(fixture.events.count("end") == 1)
    #expect(fixture.events.count("barrier") == 1)
    #expect(fixture.events.count("releaseReturned") == 1)
  }
}
