/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBDeviceControl
@testable import FBDeviceHID
import Foundation
import IDBConcurrency
import Testing

@MainActor
@Suite("Physical keyboard command routing", .serialized)
struct DeviceHIDKeyboardCommandTests {
  private static func sequence() throws -> DeviceHIDKeySequence {
    try DeviceHIDKeySequence([.down(4), .up(4)])
  }

  @Test func preparationFailureDoesNotReachEitherRuntimeOrTransport() async throws {
    let device = DeviceHIDRetentionTests.makeInertDevice()
    let entered = Atomic(wrappedValue: [String]())
    let command = DeviceHIDCommands(
      device: device,
      checkRuntime: { entered.sync { $0.append("touch-runtime") } },
      checkKeyboardRuntime: { entered.sync { $0.append("keyboard-runtime") } },
      prepareKeyboard: { _, _ in throw DeviceHIDError.preparationFailed("test producer failure") },
      makeButtonTransport: { _ in
        entered.sync { $0.append("transport") }
        return DeviceHIDFixture().transport
      })
    let sequence = try Self.sequence()
    await #expect(throws: DeviceHIDError.self) { try await command.keys(sequence) }
    #expect(entered.wrappedValue.isEmpty)
  }

  @Test func keyboardGateFailureDoesNotConstructTransport() async throws {
    let device = DeviceHIDRetentionTests.makeInertDevice()
    let entered = Atomic(wrappedValue: [String]())
    let command = DeviceHIDCommands(
      device: device,
      checkRuntime: { entered.sync { $0.append("touch-runtime") } },
      checkKeyboardRuntime: {
        entered.sync { $0.append("keyboard-runtime") }
        throw DeviceHIDError.unsupportedRuntime("test mismatch")
      },
      prepareKeyboard: { _, sequence in DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence) },
      makeButtonTransport: { _ in
        entered.sync { $0.append("transport") }
        return DeviceHIDFixture().transport
      })
    let sequence = try Self.sequence()
    await #expect(throws: DeviceHIDError.self) { try await command.keys(sequence) }
    #expect(entered.wrappedValue == ["keyboard-runtime"])
  }

  @Test func keyboardUsesItsGateAndThePreparedButtonTransport() async throws {
    let device = DeviceHIDRetentionTests.makeInertDevice()
    let udid = device.udid
    let identifier = UUID()
    let fixture = DeviceHIDFixture()
    let entered = Atomic(wrappedValue: [String]())
    let command = DeviceHIDCommands(
      device: device,
      checkRuntime: { Issue.record("Keyboard used the touch runtime gate") },
      checkKeyboardRuntime: { entered.sync { $0.append("keyboard-runtime") } },
      makeTransport: { _ in
        Issue.record("Keyboard constructed a digitizer transport")
        return fixture.transport
      },
      prepareKeyboard: { selected, sequence in
        #expect(selected == udid)
        entered.sync { $0.append("preparation") }
        return DeviceHIDPreparedKeyboard(deviceIdentifier: identifier, sequence: sequence)
      },
      makeButtonTransport: { selected in
        #expect(selected == identifier)
        entered.sync { $0.append("button-transport") }
        return fixture.transport
      })
    try await command.keys(Self.sequence())
    #expect(entered.wrappedValue == ["preparation", "keyboard-runtime", "button-transport"])
    #expect(fixture.state.sync { $0.keys } == [[4], [4]])
    #expect(fixture.events.count("acquire") == 1)
    #expect(fixture.events.count("end") == 1)
    #expect(fixture.events.count("releaseReturned") == 1)
  }

  @Test func keyboardSharesBusyAdmissionAndStickyQuarantine() async throws {
    let device = DeviceHIDRetentionTests.makeInertDevice()
    let fixture = DeviceHIDFixture(block: "start", fail: "end")
    defer { fixture.gate.open() }
    let prepared = Atomic(wrappedValue: 0)
    let command = DeviceHIDCommands(
      device: device, checkKeyboardRuntime: {},
      prepareTouch: { _, _ in
        Issue.record("Rejected touch reached preparation")
        throw DeviceHIDError.preparationFailed("unexpected touch")
      },
      prepareButton: { _, _, _ in
        Issue.record("Rejected button reached preparation")
        throw DeviceHIDError.preparationFailed("unexpected button")
      },
      prepareKeyboard: { _, sequence in
        prepared.sync { $0 += 1 }
        return DeviceHIDPreparedKeyboard(deviceIdentifier: UUID(), sequence: sequence)
      },
      makeButtonTransport: { _ in fixture.transport })
    let sequence = try Self.sequence()
    let task = Task { try await command.keys(sequence) }
    try await fixture.events.waitFor("start")
    for kind in 0...2 {
      do {
        switch kind {
        case 0: try await command.keys(sequence)
        case 1: try await command.button(.home)
        default: try await command.touch(.tap(x: 1, y: 1))
        }
        Issue.record("Overlapping keyboard input accepted")
      } catch DeviceHIDError.busy {
      } catch { Issue.record("Unexpected error: \(error)") }
    }
    fixture.gate.open()
    await #expect(throws: DeviceHIDError.self) { try await task.value }
    for kind in 0...2 {
      do {
        switch kind {
        case 0: try await command.keys(sequence)
        case 1: try await command.button(.home)
        default: try await command.touch(.tap(x: 1, y: 1))
        }
        Issue.record("Quarantined keyboard input accepted")
      } catch DeviceHIDError.uncertainState {
      } catch { Issue.record("Unexpected error: \(error)") }
    }
    #expect(prepared.wrappedValue == 1)
    #expect(fixture.events.count("start") == 1)
    #expect(fixture.events.count("end") == 1)
    #expect(fixture.events.count("acquire") == 1)
  }

  @Test func emptyUSTextDoesNotPrepareOrConstructTransport() async throws {
    let device = DeviceHIDRetentionTests.makeInertDevice()
    let command = DeviceHIDCommands(
      device: device,
      checkKeyboardRuntime: { Issue.record("Empty text reached runtime work") },
      prepareKeyboard: { _, _ in
        Issue.record("Empty text reached preparation")
        throw DeviceHIDError.preparationFailed("unexpected preparation")
      },
      makeButtonTransport: { _ in
        Issue.record("Empty text constructed a transport")
        return DeviceHIDFixture().transport
      })
    try await command.keys(.text("", layout: "US"))
  }
}
