/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

enum TeardownContextError: Error, Sendable {
  case emptyContext
  case cleanupAlreadyPerformed
}

private final class TeardownContextImpl: @unchecked Sendable {

  private struct State {
    var cleanupList: [() async throws -> Void] = []
    var cleanupPerformed = false
  }

  private let state = Atomic<State>(wrappedValue: State())

  var cleanupPerformed: Bool {
    state.sync { $0.cleanupPerformed }
  }

  func add(cleanup: @escaping () async throws -> Void) throws {
    try state.sync { state in
      guard !state.cleanupPerformed else {
        throw TeardownContextError.cleanupAlreadyPerformed
      }
      state.cleanupList.append(cleanup)
    }
  }

  func performCleanup() async throws {
    let cleanups: [() async throws -> Void] = try state.sync { state in
      guard !state.cleanupPerformed else {
        throw TeardownContextError.cleanupAlreadyPerformed
      }
      state.cleanupPerformed = true
      let list = state.cleanupList
      state.cleanupList = []
      return list
    }
    var firstError: (any Error)?
    for cleanup in cleanups.reversed() {
      do {
        try await cleanup()
      } catch {
        if firstError == nil {
          firstError = error
        }
      }
    }
    if let firstError {
      throw firstError
    }
  }
}

/// Coordinates LIFO cleanup of resources created inside a task scope:
///
/// ```
/// try await TeardownContext.withAutocleanup {
///   let tmpDir = createTemporaryDirectory()
///   try TeardownContext.current.addCleanup { try FileManager.default.removeItem(atPath: tmpDir) }
///   addFiles(to: tmpDir)
/// }
/// ```
public final class TeardownContext: Sendable {

  @TaskLocal public static var current: TeardownContext = .init(emptyContext: ())

  private let contextImpl: TeardownContextImpl?
  private let codeLocation: CodeLocation
  private let isAutocleanup: Bool

  private init(emptyContext: ()) {
    self.contextImpl = nil
    self.isAutocleanup = false
    self.codeLocation = .init(function: nil, file: "", line: 0, column: 0)
  }

  private init(isAutocleanup: Bool, function: String = #function, file: String = #file, line: Int = #line, column: Int = #column) {
    self.contextImpl = TeardownContextImpl()
    self.isAutocleanup = isAutocleanup
    self.codeLocation = .init(function: function, file: file, line: line, column: column)
  }

  /// Runs `operation` with a fresh `TeardownContext.current`, then performs its cleanups on every exit path.
  public static func withAutocleanup<T>(function: String = #function, file: String = #file, line: Int = #line, column: Int = #column, operation: nonisolated(nonsending) () async throws -> T) async throws -> T {
    let context = TeardownContext(isAutocleanup: true, function: function, file: file, line: line, column: column)
    let result: Result<T, any Error>
    do {
      result = .success(try await TeardownContext.$current.withValue(context, operation: operation))
    } catch {
      result = .failure(error)
    }
    switch result {
    case let .success(value):
      if Task.isCancelled {
        // Run teardown outside the caller's cancellation while still joining before returning,
        // so cancellable async cleanups run to completion.
        try await Task { try await context.performCleanup() }.value
      } else {
        try await context.performCleanup()
      }
      return value
    case let .failure(operationError):
      // Run teardown outside the caller's cancellation while still joining before rethrowing,
      // so cancellable async cleanups run to completion even after CancellationError.
      await Task { try? await context.performCleanup() }.value
      throw operationError
    }
  }

  /// Cleanups run in LIFO order when the context is torn down.
  public func addCleanup(_ cleanup: @escaping () async throws -> Void) throws {
    guard let contextImpl else {
      throw TeardownContextError.emptyContext
    }
    try contextImpl.add(cleanup: cleanup)
  }

  /// This method should be called explicitly. Relying on deinit is programmer error.
  func performCleanup() async throws {
    guard let contextImpl else {
      throw TeardownContextError.emptyContext
    }
    try await contextImpl.performCleanup()
  }

  deinit {
    if let contextImpl, !contextImpl.cleanupPerformed {

      if !Task.isCancelled && !isAutocleanup {
        // A cancelled task may never reach its explicit cleanup, so only a live, non-autocleanup context
        // left uncleaned is a programmer error. `Task.isCancelled` is unreliable in deinit, which is why
        // `isAutocleanup` narrows the assertion further.
        assertionFailure("Context was not cleaned up explicitly. \(codeLocation)")
      }

      Task {
        try? await contextImpl.performCleanup()
      }
    }
  }
}
