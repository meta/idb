/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreGraphics
@testable import FBDeviceHID
import Foundation
import IDBConcurrency
import Testing

@Suite("Bounded physical contact traversal")
struct DeviceHIDContactTraversalTests {
  @Test func nearLimitTwoFingerRecipePreservesPositionsAndDelay() async throws {
    let fixture = DeviceHIDFixture()
    var prepared = DeviceHIDFixture.prepared(point: CGPoint(x: 0.1, y: 0.2))
    prepared.secondPoint = CGPoint(x: 0.8, y: 0.2)
    let positions = (1...254).map { index in
      let fraction = Double(index) / 254
      return DeviceHIDPosition(
        point: CGPoint(x: 0.1 + 0.3 * fraction, y: 0.2 + 0.2 * fraction),
        delay: index == 128 ? 0.02 : 0,
        secondPoint: CGPoint(x: 0.8 - 0.2 * fraction, y: 0.2 + 0.2 * fraction))
    }
    let operation = DeviceHIDOperation(transport: fixture.transport, prepared: prepared, positions: positions, quarantine: {})
    try await operation.run().get()
    let last = try #require(positions.last)
    #expect(fixture.state.sync { $0.points } == [prepared.point] + positions.map(\.point) + [last.point])
    #expect(fixture.state.sync { $0.secondPoints } == [prepared.secondPoint] + positions.map(\.secondPoint) + [last.secondPoint])
    #expect(fixture.events.count("position") == 254)
    #expect(fixture.events.count("start") == 1)
    #expect(fixture.events.count("end") == 1)
    #expect(fixture.events.count("barrier") == 1)
    let held = try #require(fixture.events.time("position128Returned"))
    let next = try #require(fixture.events.time("position129"))
    #expect(held.duration(to: next) >= .seconds(0.02))
  }

  @Test func indexedUpdatesRejectOutOfRangeWithoutChangingPayload() throws {
    let point = CGPoint(x: 0.2, y: 0.3)
    let second = CGPoint(x: 0.7, y: 0.3)
    let plan = DeviceHIDContactPlan(
      contact: .touch(point, secondPoint: second), duration: 0,
      positions: [DeviceHIDPosition(point: point, delay: 0.1, secondPoint: second)])
    #expect(plan.update(at: -1) == nil)
    #expect(plan.update(at: 1) == nil)
    let update = try #require(plan.update(at: 0))
    guard case let .touch(actual, actualSecond) = update.contact else {
      Issue.record("Touch update changed kind")
      return
    }
    #expect(actual == point)
    #expect(actualSecond == second)
    #expect(update.delay == 0.1)
  }
}
