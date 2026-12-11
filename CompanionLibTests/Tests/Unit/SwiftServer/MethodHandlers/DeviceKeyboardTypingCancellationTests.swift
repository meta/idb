/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBDeviceHID
import FBKeyboardCore
import Foundation
import GRPCCore
import IDBConcurrency
import IDBGRPCSwift
import SwiftProtobuf
import Testing

@Suite("Physical layout preparation cancellation")
struct DeviceKeyboardTypingCancellationTests {
  private final class ReadGate: Sendable {
    private let condition = NSConditionLock(condition: 0)
    func wait() {
      condition.lock(whenCondition: 1)
      condition.unlock()
    }
    func open() {
      condition.lock()
      condition.unlock(withCondition: 1)
    }
  }

  @Test func preCancelledLoadNeverStartsAFileRead() async {
    let reads = Atomic(wrappedValue: 0)
    let cancelled = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try await DeviceKeyboardTyping.load(layout: "Test", runtimeRoot: "/test") { _ in
          reads.sync { $0 += 1 }
          return Data()
        }
        return false
      } catch is CancellationError { return true } catch { return false }
    }.value
    #expect(cancelled)
    #expect(reads.wrappedValue == 0)
  }

  @Test(arguments: [1, 2])
  func blockedFileReadDoesNotHoldTheCancelledCaller(_ blockedRead: Int) async throws {
    let gate = ReadGate()
    defer { gate.open() }
    let started = AsyncStream<Void>.makeStream()
    let retired = AsyncStream<Void>.makeStream()
    let reads = Atomic(wrappedValue: 0)
    let inventory = try PropertyListSerialization.data(fromPropertyList: ["Test": ["KeyLayoutFileName": "Test.uchr"]], format: .binary, options: 0)
    let data = KeyboardLayoutFixture.data()
    let load = Task {
      try await DeviceKeyboardTyping.load(layout: "Test", runtimeRoot: "/test") { _ in
        let count = reads.sync { reads in
          reads += 1
          return reads
        }
        if count == blockedRead {
          started.continuation.yield(())
          started.continuation.finish()
          gate.wait()
          retired.continuation.yield(())
          retired.continuation.finish()
        }
        return count == 1 ? inventory : data
      }
    }
    var start = started.stream.makeAsyncIterator()
    _ = await start.next()
    load.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await Task<KeyboardLayoutMap, any Error>.timeout(nanoseconds: 1_000_000_000) { try await load.value }
    }
    #expect(reads.wrappedValue == blockedRead)
    gate.open()
    var retirement = retired.stream.makeAsyncIterator()
    _ = await retirement.next()
  }

  @Test func successfulReadAndLayoutConstructionPublishNormally() async throws {
    let inventory = try PropertyListSerialization.data(fromPropertyList: ["Test": ["KeyLayoutFileName": "Test.uchr"]], format: .binary, options: 0)
    let data = KeyboardLayoutFixture.data()
    let map = try await DeviceKeyboardTyping.load(layout: "Test", runtimeRoot: "/test") { path in
      path.hasSuffix(".plist") ? inventory : data
    }
    #expect(map.text(typedBy: [KeyboardStroke(usage: 4)]) == "a")
  }

  @Test func cancellationDuringTextResolutionRejectsBeforeRecipeAcceptance() async throws {
    let stream = AsyncStream<Idb_HIDEvent> { continuation in
      continuation.yield(
        .with {
          $0.text = .with {
            $0.text = "a"
            $0.layout = "Test"
          }
        })
      continuation.finish()
    }
    await #expect(throws: CancellationError.self) {
      _ = try await DeviceHIDRequest.read(from: stream) { _, _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return try .text("a", layout: "US")
      }
    }
  }
}
