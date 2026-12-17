/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import Foundation
import os

/// Keeps the latest output requests VoiceOver logged in one simulator, by reading its log there.
///
/// One per simulator. It starts the stream when VoiceOver is turned on through idb, or else on its first read, rather
/// than when the simulator is first used, so that a simulator nobody asks about VoiceOver runs no debug-level log
/// stream. It starts the stream again after it ends, as it does when the simulator shuts down, with an empty buffer.
final class VoiceOverOutputLogReader: Sendable {
  /// Starts `log` with `arguments` in the simulator, writing to `consumer`, and returns once it runs.
  typealias StartStream = @Sendable (_ arguments: [String], _ consumer: any DataConsumer) async throws -> any LogOperation

  enum Status: Equatable, Sendable {
    case notStarted
    /// Reading since the companion's clock read `since`, as ISO 8601.
    case reading(since: String)
    /// Not reading, and why.
    case unavailable(String)
  }

  struct Snapshot: Equatable, Sendable {
    /// Newest first, with the requests that could not be read in their places.
    var items: [VoiceOverOutputLogItem]
    var status: Status

    /// The requests that could be read, newest first.
    var requests: [VoiceOverOutputRequest] {
      items.compactMap { item in
        guard case let .request(request) = item else {
          return nil
        }
        return request
      }
    }
  }

  private struct State {
    var buffer = VoiceOverOutputRequestBuffer()
    var status = Status.notStarted
    var stream: Task<Void, Never>?
    var generation = 0
    /// Opens once this generation's stream runs or has failed to start.
    var starting: AsyncEvent<Void>?
    /// The record's texts, newest first, at this stream's last read, since the stream or VoiceOver last started.
    var lastRecord: [String]?
    /// The record's texts, newest first, when the stream started: empty when it started before VoiceOver, whose record
    /// starts again with it, and nil until the first read after a start that cannot tell.
    var preStream: [String]?
    /// Whether the stream ran when VoiceOver started, so it saw everything VoiceOver logged since.
    var sinceVoiceOverStart = false
    /// How many times `stop()` has run, so a start asked for before a stop does not run after it.
    var stops = 0
    /// Whether `stop()` ran since the last start, which means VoiceOver is off.
    var stoppedSinceStart = false
  }

  /// What the reader knows about one read's record.
  struct Known: Equatable, Sendable {
    /// See `VoiceOverSpeechMerge.Context.preStreamStart`.
    var preStreamStart: Int
    /// Whether the record holds only VoiceOver's start-up announcement, which VoiceOver does not log.
    var startAnnouncement: Bool
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let startStream: StartStream
  private let now: @Sendable () -> Date
  private let didStop: @Sendable (String) -> Void

  /// `didStop` hears why each stream stopped by itself, once its status says so.
  init(
    startStream: @escaping StartStream, now: @escaping @Sendable () -> Date = Date.init, didStop: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.startStream = startStream
    self.now = now
    self.didStop = didStop
  }

  deinit {
    // Cancelling the wait terminates `log`. It runs outside `state`, because a cancellation can deliver a last line,
    // which takes `state` again.
    let stream = state.withLock { $0.stream }
    stream?.cancel()
  }

  var snapshot: Snapshot {
    state.withLock { Snapshot(items: $0.buffer.items, status: $0.status) }
  }

  /// Starts the stream unless it is reading, and returns once it runs or has failed to start: true when the stream
  /// started during this call, whether this call or a concurrent one started it. The status is final when it returns:
  /// `.reading` for a running stream, `.unavailable` for one that failed to start.
  ///
  /// `beforeVoiceOver` says that VoiceOver is about to start, so everything it speaks from now on is logged while the
  /// stream runs, and its record starts again. With `unlessStoppedSince`, a value of `stops` read when the start was
  /// asked for, the call does nothing once `stop()` has run since then.
  @discardableResult
  func startIfNeeded(beforeVoiceOver: Bool = false, unlessStoppedSince stops: Int? = nil) async -> Bool {
    enum Start {
      case stopped
      case running
      case joining(AsyncEvent<Void>)
      case starting(generation: Int, started: AsyncEvent<Void>)
    }
    let since = now().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    let start: Start = state.withLock { state in
      if let stops, stops != state.stops {
        return .stopped
      }
      state.stoppedSinceStart = false
      if beforeVoiceOver {
        // VoiceOver starts again, with a record of its own: requests an earlier VoiceOver logged are not its.
        state.buffer = VoiceOverOutputRequestBuffer()
        state.preStream = []
        state.sinceVoiceOverStart = true
        state.lastRecord = nil
      }
      if case .reading = state.status {
        if let starting = state.starting, !starting.hasHappened {
          return .joining(starting)
        }
        return .running
      }
      state.generation += 1
      state.buffer = VoiceOverOutputRequestBuffer()
      state.status = .reading(since: since)
      state.lastRecord = nil
      if !beforeVoiceOver {
        state.preStream = nil
        state.sinceVoiceOverStart = false
      }
      let started = AsyncEvent<Void>()
      state.starting = started
      return .starting(generation: state.generation, started: started)
    }
    switch start {
    case .stopped, .running:
      return false
    case let .joining(started):
      _ = try? await started.wait()
      return true
    case let .starting(generation, started):
      launch(generation: generation, started: started)
      _ = try? await started.wait()
      return true
    }
  }

  /// Runs `log` for `generation`. `started` opens once it runs, or once its failure is in the status.
  private func launch(generation: Int, started: AsyncEvent<Void>) {
    // On the thread that read the line: `receive` only takes `state` briefly, and a line is in the buffer once `log`
    // has delivered it.
    let consumer = LineConsumer(delivery: .synchronous) { [weak self] (line: String) in
      self?.receive(line, generation: generation)
    }
    let startStream = self.startStream
    let stream = Task { [weak self] in
      let operation: any LogOperation
      do {
        operation = try await startStream(VoiceOverOutputLog.streamArguments, consumer)
      } catch {
        self?.stopped(generation: generation, reason: "`log stream` did not start: \(error.localizedDescription)")
        started.happen(())
        return
      }
      started.happen(())
      let reason: String
      do {
        try await operation.waitUntilCompleted()
        reason = "the log stream ended"
      } catch {
        // Any error ends this stream, a cancellation included. `stopped` ignores a superseded generation, and after
        // `deinit` there is no reader to update.
        reason = "the log stream ended: \(error.localizedDescription)"
      }
      self?.stopped(generation: generation, reason: reason)
    }
    let superseded = state.withLock { state -> Bool in
      guard state.generation == generation else {
        return true
      }
      state.stream = stream
      return false
    }
    if superseded {
      stream.cancel()
    }
  }

  /// Read together, so no stop falls between them: how many times `stop()` has run (see
  /// `startIfNeeded(beforeVoiceOver:unlessStoppedSince:)`), and whether it ran since the last start. `stop()` runs only
  /// when VoiceOver turns off, so then VoiceOver is off.
  var stopState: (stops: Int, stoppedSinceStart: Bool) {
    state.withLock { ($0.stops, $0.stoppedSinceStart) }
  }

  /// Stops the stream and forgets what it read. The next start begins again.
  func stop() {
    let stream = state.withLock { state -> Task<Void, Never>? in
      state.stops += 1
      state.stoppedSinceStart = true
      state.generation += 1
      state.buffer = VoiceOverOutputRequestBuffer()
      state.status = .notStarted
      state.lastRecord = nil
      state.preStream = nil
      state.sinceVoiceOverStart = false
      // A start in flight still opens its event: `launch` signals it whatever the generation.
      state.starting = nil
      defer { state.stream = nil }
      return state.stream
    }
    // Outside `state`, for the reason `deinit` gives.
    stream?.cancel()
  }

  /// Records this read's record as the one from when the stream started, the first time after a start that could not
  /// tell, and says what is known about its entries.
  func prepare(record: [String]) -> Known {
    state.withLock { state in
      let preStream = state.preStream ?? record
      state.preStream = preStream
      return Known(
        preStreamStart: VoiceOverSpeechMerge.preStreamStart(of: record, preStream: preStream),
        startAnnouncement: state.sinceVoiceOverStart && record.count == 1)
    }
  }

  /// Whether this stream's last read had this record.
  func readLast(_ record: [String]) -> Bool {
    state.withLock { $0.lastRecord == record }
  }

  /// Remembers the record of this stream's read.
  func remember(_ record: [String]) {
    state.withLock { $0.lastRecord = record }
  }

  private func receive(_ line: String, generation: Int) {
    let parsed = VoiceOverOutputLog.parse(line)
    state.withLock { state in
      guard state.generation == generation else {
        return
      }
      if state.buffer.receive(parsed) == .voiceOverRestarted {
        // VoiceOver's record starts again with it, while this stream runs, so an earlier record says nothing now.
        state.lastRecord = nil
        state.preStream = []
        state.sinceVoiceOverStart = true
      }
    }
  }

  private func stopped(generation: Int, reason: String) {
    let current = state.withLock { state -> Bool in
      guard state.generation == generation else {
        return false
      }
      state.status = .unavailable(reason)
      state.stream = nil
      return true
    }
    if current {
      didStop(reason)
    }
  }
}
