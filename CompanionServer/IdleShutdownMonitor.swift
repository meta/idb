/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Dispatch
import Foundation

/// Shuts a server down after a period without activity. While a request is being
/// processed the countdown is paused (`beginActivity()`); it restarts at the full
/// `timeout` once processing completes (`endActivity()`). If `timeout` elapses
/// with nothing in flight, `onTimeout` is invoked exactly once.
///
/// `@unchecked Sendable`: the timer and in-flight counter are guarded by `lock`,
/// so the begin/end calls (on cooperative threads) and the timer's own firing (on
/// `queue`) are serialised.
final class IdleShutdownMonitor: @unchecked Sendable {
  private let timeout: TimeInterval
  private let onTimeout: @Sendable () -> Void
  private let queue = DispatchQueue(label: "com.facebook.idb.companionserver.idle")
  private let lock = NSLock()
  private var timer: (any DispatchSourceTimer)?
  private var started = false
  private var inFlight = 0
  private var generation = 0
  private var finished = false

  init(timeout: TimeInterval, onTimeout: @escaping @Sendable () -> Void) {
    self.timeout = timeout
    self.onTimeout = onTimeout
  }

  /// Starts the countdown if nothing is in flight. Call once, when the server is listening.
  func start() {
    lock.lock()
    defer { lock.unlock() }
    guard !started, !finished else { return }
    started = true
    if inFlight == 0 {
      armLocked()
    }
  }

  /// Marks a request as in flight, pausing the countdown until it completes.
  func beginActivity() {
    lock.lock()
    defer { lock.unlock() }
    guard !finished else { return }
    inFlight += 1
    invalidateLocked()
  }

  /// Marks an in-flight request complete; when none remain and the monitor has started,
  /// restarts the countdown at the full `timeout`.
  func endActivity() {
    lock.lock()
    defer { lock.unlock() }
    guard !finished else { return }
    if inFlight > 0 {
      inFlight -= 1
    }
    if started, inFlight == 0 {
      armLocked()
    }
  }

  /// Cancels the countdown without invoking `onTimeout`.
  func stop() {
    lock.lock()
    defer { lock.unlock() }
    finished = true
    invalidateLocked()
  }

  // MARK: - Timer (callers must hold `lock`)

  private func armLocked() {
    generation += 1
    let armedGeneration = generation
    let newTimer = DispatchSource.makeTimerSource(queue: queue)
    newTimer.setEventHandler { [weak self] in self?.fire(generation: armedGeneration) }
    newTimer.schedule(deadline: .now() + timeout)
    timer?.cancel()
    timer = newTimer
    newTimer.resume()
  }

  private func invalidateLocked() {
    generation += 1
    timer?.cancel()
    timer = nil
  }

  func fire(generation armedGeneration: Int) {
    lock.lock()
    guard !finished, armedGeneration == generation, inFlight == 0 else {
      lock.unlock()
      return
    }
    finished = true
    timer?.cancel()
    timer = nil
    lock.unlock()
    onTimeout()
  }
}
