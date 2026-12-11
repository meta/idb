/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBDeviceHID
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing

@Suite
struct PhysicalKeyboardTranslationTests {
  private struct StreamFailed: Error {}

  private static func key(_ usage: UInt64, _ direction: Idb_HIDEvent.HIDDirection) -> Idb_HIDEvent {
    .with {
      $0.press = .with {
        $0.direction = direction
        $0.action.key = .with { $0.keycode = usage }
      }
    }
  }

  private static func delay(_ duration: Double) -> Idb_HIDEvent {
    .with { $0.delay = .with { $0.duration = duration } }
  }

  private static func text(_ value: String, layout: String = "US") -> Idb_HIDEvent {
    .with {
      $0.text = .with {
        $0.text = value
        $0.layout = layout
      }
    }
  }

  private static func read(_ messages: [Idb_HIDEvent], error: (any Error)? = nil) async throws -> DeviceHIDRequest {
    let stream = AsyncThrowingStream<Idb_HIDEvent, any Error> { continuation in
      for message in messages { continuation.yield(message) }
      continuation.finish(throwing: error)
    }
    return try await DeviceHIDRequest.read(from: stream)
  }

  @Test func pairedKeysAndHoldRouteToKeyboard() async throws {
    let request = try await Self.read([Self.key(4, .down), Self.delay(0.25), Self.key(4, .up)])
    guard case .keys = request else {
      Issue.record("A complete key recipe did not route to the keyboard")
      return
    }
  }

  @Test func chordAndSubsequentKeyRouteToKeyboard() async throws {
    let request = try await Self.read([
      Self.key(0xE1, .down), Self.key(4, .down), Self.key(4, .up), Self.key(0xE1, .up),
      Self.delay(0.1), Self.key(5, .down), Self.key(5, .up),
    ])
    guard case .keys = request else {
      Issue.record("A complete chord and subsequent key did not route to the keyboard")
      return
    }
  }

  @Test(arguments: ["a", "A!\n\t", ""])
  func soleUSTextRoutesToKeyboard(_ text: String) async throws {
    let request = try await Self.read([Self.text(text)])
    guard case .keys = request else {
      Issue.record("A sole US text event did not route to the keyboard")
      return
    }
  }

  @Test(arguments: ["", "FR", "com.apple.keylayout.French"])
  func missingOrUnsupportedTextLayoutIsInvalid(_ layout: String) async {
    await #expect {
      _ = try await Self.read([Self.text("a", layout: layout)])
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test(arguments: ["é", "🙂"])
  func nonASCIITextIsInvalid(_ text: String) async {
    await #expect {
      _ = try await Self.read([Self.text(text)])
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test func oversizedTextIsInvalid() async {
    await #expect {
      _ = try await Self.read([Self.text(String(repeating: "A", count: 65))])
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test func mixedTextRecipesAreUnsupported() async {
    let keys = [Self.key(4, .down), Self.key(4, .up)]
    for messages in [
      [Self.text("a"), Self.text("b")],
      [Self.text("a"), Self.delay(0.1)],
      [Self.delay(0.1), Self.text("a")],
      [Self.text("a")] + keys,
      keys + [Self.text("a")],
    ] {
      await #expect {
        _ = try await Self.read(messages)
      } throws: { error in
        (error as? RPCError)?.code == .unimplemented
      }
    }
  }

  @Test func keysCannotMixWithTouchOrButtonsInEitherOrder() async {
    let keys = [Self.key(4, .down), Self.key(4, .up)]
    let touch: Idb_HIDEvent = .with {
      $0.press = .with {
        $0.direction = .down
        $0.action.touch = .with {
          $0.point.x = 10
          $0.point.y = 20
        }
      }
    }
    let button: Idb_HIDEvent = .with {
      $0.press = .with {
        $0.direction = .down
        $0.action.button = .with { $0.button = .home }
      }
    }
    for other in [touch, button, .with({ $0.shake = .init() })] {
      for messages in [[other] + keys, keys + [other]] {
        await #expect {
          _ = try await Self.read(messages)
        } throws: { error in
          (error as? RPCError)?.code == .unimplemented
        }
      }
    }
  }

  @Test func unknownDirectionAndMissingActionAreInvalid() async {
    let missingAction: Idb_HIDEvent = .with { $0.press = .with { $0.direction = .down } }
    for messages in [
      [Self.key(4, .UNRECOGNIZED(999)), Self.key(4, .up)],
      [missingAction, Self.key(4, .up)],
      [Self.key(4, .down), Self.key(4, .up), Idb_HIDEvent()],
    ] {
      await #expect {
        _ = try await Self.read(messages)
      } throws: { error in
        (error as? RPCError)?.code == .invalidArgument
      }
    }
  }

  @Test(arguments: [UInt64.max, 0, 0xE8])
  func unrepresentableOrUnsupportedUsageIsInvalid(_ usage: UInt64) async {
    await #expect {
      _ = try await Self.read([Self.key(usage, .down), Self.key(usage, .up)])
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test func unmatchedOrRepeatedTransitionsAreInvalid() async {
    for messages in [
      [Self.key(4, .down)],
      [Self.key(4, .up), Self.key(4, .down)],
      [Self.key(4, .down), Self.key(5, .up)],
      [Self.key(4, .down), Self.key(4, .down), Self.key(4, .up)],
      [Self.key(4, .down), Self.key(4, .up), Self.key(4, .up)],
    ] {
      await #expect {
        _ = try await Self.read(messages)
      } throws: { error in
        (error as? RPCError)?.code == .invalidArgument
      }
    }
  }

  @Test(arguments: [-0.1, Double.nan, Double.infinity, 5.0])
  func invalidHoldsAreClientErrors(_ duration: Double) async {
    await #expect {
      _ = try await Self.read([Self.key(4, .down), Self.delay(duration), Self.key(4, .up)])
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test func leadingAndTrailingDelaysAreInvalidKeyboardRecipes() async {
    let keys = [Self.key(4, .down), Self.key(4, .up)]
    for messages in [[Self.delay(0.1)] + keys, keys + [Self.delay(0.1)]] {
      await #expect {
        _ = try await Self.read(messages)
      } throws: { error in
        (error as? RPCError)?.code == .invalidArgument
      }
    }
  }

  @Test func eventLimitAppliesBeforeExecution() async throws {
    let keys = [Self.key(4, .down), Self.key(4, .up)]
    let atLimit = Array(repeating: keys, count: DeviceHIDKeySequence.maximumEvents / 2).flatMap { $0 }
    guard case .keys = try await Self.read(atLimit) else {
      Issue.record("A valid keyboard recipe at the event limit was rejected")
      return
    }
    await #expect {
      _ = try await Self.read(atLimit + keys)
    } throws: { error in
      (error as? RPCError)?.code == .invalidArgument
    }
  }

  @Test func streamFailureAfterACompleteRecipePreventsAcceptance() async {
    await #expect {
      _ = try await Self.read([Self.key(4, .down), Self.key(4, .up)], error: StreamFailed())
    } throws: { error in
      error is StreamFailed
    }
  }

  @Test func cancellationBeforeReadingPreventsAcceptance() async {
    let cancelled = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try await Self.read([Self.key(4, .down), Self.key(4, .up)])
        return false
      } catch is CancellationError {
        return true
      } catch {
        return false
      }
    }.value
    #expect(cancelled)
  }
}
