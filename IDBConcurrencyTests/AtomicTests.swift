/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
@testable import IDBConcurrency
import Testing

@Suite
struct AtomicTests {

  @Test
  func atomicSync() throws {
    let counter = Atomic(wrappedValue: 0)

    let iterationCount = 1000
    DispatchQueue.concurrentPerform(iterations: iterationCount) { _ in
      counter.sync {
        $0 += 1
      }
    }

    #expect(counter.wrappedValue == iterationCount, "Counters don't match. Caution: this may be flaky, because it tests possible race condition.")
  }

  @Test
  func concurrentReadNoCrash() {
    @Atomic var counter = 10

    DispatchQueue.concurrentPerform(iterations: 1000) { _ in
      #expect(counter == 10, "This should never fail, we test for concurrent read crashes")
    }
  }

  @Test
  func atomicSet() {
    let counter = Atomic(wrappedValue: 0)
    let testableCounter = Atomic(wrappedValue: 0)

    let iterationCount = 1000
    DispatchQueue.concurrentPerform(iterations: iterationCount) { _ in

      // We assume that "sync" works and use that as a reference to test "set"
      let etalonCounter = counter.sync { c -> Int in
        c += 1
        return c
      }
      testableCounter.set(etalonCounter)
    }

    #expect(counter.wrappedValue == iterationCount)
    #expect((1...iterationCount).contains(testableCounter.wrappedValue), "set never stored a value")
  }
}
