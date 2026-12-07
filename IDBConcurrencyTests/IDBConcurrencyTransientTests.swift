/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
@testable import IDBConcurrency
import Testing
import os

@Suite
struct IDBConcurrencyTransientTests {

  // MARK: - Mutex Tests

  @Test
  func mutexSyncThrows() {
    struct TestError: Error {}
    let mutex = Mutex()
    #expect(throws: (any Error).self) { try mutex.sync { throw TestError() } }
  }

  @Test
  func mutexConcurrentAccess() {
    let mutex = Mutex()
    // Each increment reads and writes in separate critical sections of its own lock, so only `mutex`
    // keeps increments from being lost.
    let counter = OSAllocatedUnfairLock(initialState: 0)
    DispatchQueue.concurrentPerform(iterations: 1000) { _ in
      mutex.sync {
        let value = counter.withLock { $0 }
        counter.withLock { $0 = value + 1 }
      }
    }
    #expect(counter.withLock { $0 } == 1000)
  }

  // MARK: - CodeLocation Tests

  @Test
  func codeLocationDescriptionWithFunction() {
    let location = CodeLocation(function: "testFunc", file: "TestFile.swift", line: 10, column: 5)
    #expect(location.description == "Located at file: TestFile.swift, line: 10, column: 5, function: testFunc")
  }

  @Test
  func codeLocationDescriptionWithoutFunction() {
    let location = CodeLocation(function: nil, file: "TestFile.swift", line: 10, column: 5)
    #expect(location.description == "Located at file: TestFile.swift, line: 10, column: 5")
  }

  // MARK: - TaskTimeoutError Tests

  @Test
  func taskTimeoutErrorDescription() {
    let location = CodeLocation(function: "myFunc", file: "File.swift", line: 1, column: 1)
    let error = TaskTimeoutError(location: location)
    #expect(error.errorDescription?.contains("timeout") == true)
    #expect(error.errorDescription?.contains("File.swift") == true)
  }

  // MARK: - Task.select Tests

  @Test
  func selectReturnsFirstCompletedTask() async {
    let fast = Task<Int, Never> { 1 }
    let slow = Task<Int, Never> {
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      return 2
    }
    let winner = await Task.select(fast, slow)
    let value = await winner.value
    #expect(value == 1)
    slow.cancel()
  }

  @Test
  func selectWithSequence() async {
    let tasks = (0..<3).map { i in
      Task<Int, Never> {
        if i == 1 {
          return 99
        }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        return i
      }
    }
    let winner = await Task.select(tasks)
    let value = await winner.value
    #expect(value == 99)
    for task in tasks { task.cancel() }
  }

  @Test
  func selectCancellationCancelsTasks() async throws {
    let task1 = Task<Int, Never> {
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      return 1
    }
    let task2 = Task<Int, Never> {
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      return 2
    }

    let selectTask = Task<Task<Int, Never>, Never> {
      await Task.select(task1, task2)
    }

    // Give select time to register tasks, then cancel
    try? await Task.sleep(nanoseconds: 50_000_000)
    selectTask.cancel()

    // After cancellation, the underlying tasks should be cancelled
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(task1.isCancelled)
    #expect(task2.isCancelled)
  }

  // MARK: - Task.timeout Tests

  @Test
  func timeoutSucceedsWhenJobCompletesInTime() async throws {
    let result = try await Task.timeout(nanoseconds: 1_000_000_000) {
      return 42
    }
    #expect(result == 42)
  }

  @Test
  func timeoutThrowsWhenJobExceedsTimeout() async {
    await #expect(throws: TaskTimeoutError.self) {
      try await Task.timeout(nanoseconds: 10_000_000) {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return 1
      }
    }
  }

  @Test
  func timeoutPropagatesJobError() async {
    struct JobError: Error {}
    await #expect(throws: JobError.self) {
      try await Task.timeout(nanoseconds: 1_000_000_000) {
        throw JobError()
      }
    }
  }

  // MARK: - TeardownContext Tests

  @Test
  func withAutocleanupCallsCleanupInLIFOOrder() async throws {
    var order: [Int] = []
    try await TeardownContext.withAutocleanup {
      try TeardownContext.current.addCleanup {
        order.append(1)
      }
      try TeardownContext.current.addCleanup {
        order.append(2)
      }
      try TeardownContext.current.addCleanup {
        order.append(3)
      }
    }
    #expect(order == [3, 2, 1])
  }

  @Test
  func emptyContextThrowsOnAddCleanup() async {
    let emptyContext = TeardownContext.current
    do {
      try emptyContext.addCleanup {}
      Issue.record("Expected emptyContext error")
    } catch let contextError as TeardownContextError {
      switch contextError {
      case .emptyContext:
        break
      case .cleanupAlreadyPerformed:
        Issue.record("Unexpected error case")
      }
    } catch {
      Issue.record("Expected TeardownContextError")
    }
  }

  @Test
  func emptyContextThrowsOnPerformCleanup() async {
    let emptyContext = TeardownContext.current
    await #expect(throws: TeardownContextError.self) {
      try await emptyContext.performCleanup()
    }
  }

  @Test
  func doubleCleanupThrows() async throws {
    var cleanupCount = 0
    await #expect(throws: TeardownContextError.self) {
      try await TeardownContext.withAutocleanup {
        let context = TeardownContext.current
        try context.addCleanup {
          cleanupCount += 1
        }
        // Manually perform cleanup before autocleanup triggers
        try await context.performCleanup()
      }
    }
    #expect(cleanupCount == 1)
  }

  @Test
  func addCleanupAfterCleanupPerformedThrows() async throws {
    var context: TeardownContext?
    try await TeardownContext.withAutocleanup {
      context = TeardownContext.current
    }
    // Context cleanup already performed by withAutocleanup
    let captured = try #require(context)
    #expect(throws: TeardownContextError.self) {
      try captured.addCleanup {}
    }
  }

  @Test
  func withAutocleanupReturnsValue() async throws {
    let result = try await TeardownContext.withAutocleanup {
      return 42
    }
    #expect(result == 42)
  }

  @Test
  func withAutocleanupPropagatesError() async {
    struct TestError: Error {}
    await #expect(throws: TestError.self) {
      try await TeardownContext.withAutocleanup {
        throw TestError()
      }
    }
  }

  @Test
  func withAutocleanupRunsCleanupsBeforeRethrowingOperationError() async {
    struct TestError: Error {}
    let ran = OSAllocatedUnfairLock(initialState: false)
    let holdContext = OSAllocatedUnfairLock<TeardownContext?>(initialState: nil)
    await #expect(throws: TestError.self) {
      try await TeardownContext.withAutocleanup {
        holdContext.withLock { $0 = TeardownContext.current }
        try TeardownContext.current.addCleanup {
          ran.withLock { $0 = true }
        }
        throw TestError()
      }
    }
    #expect(ran.withLock { $0 } == true)
  }

  @Test
  func performCleanupRunsEarlierCleanupsWhenALaterOneThrows() async {
    struct CleanupError: Error {}
    let order = OSAllocatedUnfairLock(initialState: [Int]())
    await #expect(throws: CleanupError.self) {
      try await TeardownContext.withAutocleanup {
        try TeardownContext.current.addCleanup {
          order.withLock { $0.append(1) }
        }
        try TeardownContext.current.addCleanup {
          order.withLock { $0.append(2) }
          throw CleanupError()
        }
      }
    }
    #expect(order.withLock { $0 } == [2, 1])
  }

  @Test
  func withAutocleanupRunsCancellableCleanupToCompletionWhenCancelled() async {
    let cleanupFinished = OSAllocatedUnfairLock(initialState: false)
    let task = Task {
      try await TeardownContext.withAutocleanup {
        try TeardownContext.current.addCleanup {
          // A cancellable async step (like a SIGTERM grace sleep) must complete even when cancelled.
          try await Task.sleep(for: .milliseconds(10))
          cleanupFinished.withLock { $0 = true }
        }
        try await Task.sleep(for: .seconds(10))
      }
    }
    task.cancel()
    await #expect(throws: CancellationError.self) {
      try await task.value
    }
    #expect(cleanupFinished.withLock { $0 } == true)
  }

  // MARK: - FIFOStreamWriter Tests

  private struct FirstSendError: Error {}

  private final class GatedAsyncWriter: AsyncStreamWriter, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (active: 0, maxActive: 0))
    private let enteredGate = OSAllocatedUnfairLock<(signaled: Bool, waiter: CheckedContinuation<Void, Never>?)>(
      initialState: (false, nil))
    private let firstGate = OSAllocatedUnfairLock<(released: Bool, waiter: CheckedContinuation<Void, Never>?)>(
      initialState: (false, nil))

    var maxConcurrent: Int { lock.withLock { $0.maxActive } }

    func waitForFirstEntered() async {
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let alreadySignaled = enteredGate.withLock { state -> Bool in
          if state.signaled { return true }
          state.waiter = cont
          return false
        }
        if alreadySignaled { cont.resume() }
      }
    }

    func releaseFirst() {
      let cont = firstGate.withLock { state -> CheckedContinuation<Void, Never>? in
        state.released = true
        defer { state.waiter = nil }
        return state.waiter
      }
      cont?.resume()
    }

    func send(_ value: Int) async throws {
      lock.withLock { state in
        state.active += 1
        state.maxActive = max(state.maxActive, state.active)
      }
      defer { lock.withLock { $0.active -= 1 } }
      if value == 1 {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          let alreadyReleased = firstGate.withLock { state -> Bool in
            if state.released { return true }
            state.waiter = cont
            return false
          }
          let enteredWaiter = enteredGate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.signaled = true
            defer { state.waiter = nil }
            return state.waiter
          }
          enteredWaiter?.resume()
          if alreadyReleased { cont.resume() }
        }
        throw FirstSendError()
      }
    }
  }

  @Test
  func fifoStreamWriterSerializesConcurrentSendsAndPreservesErrors() async {
    let stream = GatedAsyncWriter()
    let writer = FIFOStreamWriter(stream: stream)

    let firstTask = Task<(any Error)?, Never> {
      await withCheckedContinuation { cont in
        DispatchQueue.global().async {
          do {
            try writer.send(1)
            cont.resume(returning: nil)
          } catch {
            cont.resume(returning: error)
          }
        }
      }
    }

    // Wait until send(1) is parked inside stream.send(1).
    await stream.waitForFirstEntered()

    let secondTask = Task<(any Error)?, Never> {
      await withCheckedContinuation { cont in
        DispatchQueue.global().async {
          do {
            try writer.send(2)
            cont.resume(returning: nil)
          } catch {
            cont.resume(returning: error)
          }
        }
      }
    }

    // Release send(1): caller 1 must receive FirstSendError, caller 2 must run
    // only after caller 1 completes (maxConcurrent == 1) and succeed.
    stream.releaseFirst()
    let firstError = await firstTask.value
    let secondError = await secondTask.value
    #expect(stream.maxConcurrent == 1)
    #expect(firstError is FirstSendError)
    #expect(secondError == nil)
  }

  @Test
  func timeoutDoesNotCancelTimedOutJobTask() async {
    let state = OSAllocatedUnfairLock<(cancelled: Bool, waiter: CheckedContinuation<Void, Never>?)>(
      initialState: (false, nil))
    await #expect(throws: TaskTimeoutError.self) {
      try await Task.timeout(nanoseconds: 10_000_000) {
        await withTaskCancellationHandler {
          await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyCancelled = state.withLock { s -> Bool in
              if s.cancelled { return true }
              s.waiter = cont
              return false
            }
            if alreadyCancelled { cont.resume() }
          }
        } onCancel: {
          let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.cancelled = true
            defer { s.waiter = nil }
            return s.waiter
          }
          cont?.resume()
        }
        return 1
      }
    }
    // FIXME: BUG! Task.timeout uses Task.select without cancelling the losing
    // job task, so the timed-out job keeps running in the background.
    // Flipped in the next diff.
    #expect(state.withLock { $0.cancelled } == false)
    // Release the leaked job so the test cleans up.
    let leaked = state.withLock { s -> CheckedContinuation<Void, Never>? in
      defer { s.waiter = nil }
      return s.waiter
    }
    leaked?.resume()
  }
}
