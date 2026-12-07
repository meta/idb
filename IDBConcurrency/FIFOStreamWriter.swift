/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

public protocol AsyncStreamWriter {
  associatedtype Value: Sendable

  func send(_ value: Value) async throws
}

/// Wraps any async stream writer and bridges it to synchronous world
/// preserving FIFO order of elements.
public final class FIFOStreamWriter<StreamWriter: AsyncStreamWriter & Sendable>: Sendable {

  private let stream: StreamWriter

  private let sendMutex = Mutex()

  public init(stream: StreamWriter) {
    self.stream = stream
  }

  // Carries completion and error across the condition boundary.
  // SAFETY: `done` and `error` are only read or written with `condition` held.
  // patternlint-disable-next-line unchecked-sendable
  private final class CompletionBox: @unchecked Sendable {
    private let condition = NSCondition()
    private var done = false
    private var error: (any Error)?

    func finish(with error: (any Error)?) {
      condition.lock()
      self.error = error
      self.done = true
      condition.signal()
      condition.unlock()
    }

    func wait() throws {
      condition.lock()
      while !done {
        condition.wait()
      }
      let resultError = error
      condition.unlock()
      if let resultError {
        throw resultError
      }
    }
  }

  /// Call from GCD only: blocking a Swift concurrency cooperative-pool thread here can deadlock the runtime.
  public func send(_ value: StreamWriter.Value) throws {
    // Serializes concurrent callers (e.g. stdout and stderr consumers) and gives each send its own
    // completion signal so sends never overlap or wake each other prematurely.
    try sendMutex.sync {
      let completion = CompletionBox()
      let stream = self.stream
      Task {
        do {
          try await stream.send(value)
          completion.finish(with: nil)
        } catch {
          completion.finish(with: error)
        }
      }
      try completion.wait()
    }
  }
}
