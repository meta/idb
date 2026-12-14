/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorControl
import GRPCCore
import IDBConcurrency
import IDBGRPCSwift
import SwiftProtobuf

protocol TailOperation {
  func cancel() async throws
}

extension FileContainerTailOperation: TailOperation {}

/// Starts the tail a `tail` request streams, writing its output to `consumer`.
protocol TailStarting: Sendable {
  func start(consumer: any DataConsumer) async throws -> any TailOperation
}

struct TailMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(requestStream: RequestStreamReader<Idb_TailRequest>, responseStream: RPCWriter<Idb_TailResponse>, context: ServerContext) async throws {
    guard case let .start(start) = try await requestStream.requiredNext().control
    else { throw RPCError(code: .failedPrecondition, message: "Expected start control") }

    let responseWriter = FIFOStreamWriter(stream: responseStream)
    let fileContainer = FileContainerTranslation.rawFileContainer(from: start.container)
    try await Self.tail(
      cancellation: context.cancellation,
      send: { try responseWriter.send($0) },
      awaitStop: {
        guard case .stop = try await requestStream.requiredNext().control
        else { throw RPCError(code: .failedPrecondition, message: "Expected end control") }
      },
      source: RequestedTail(commandExecutor: commandExecutor, path: start.path, fileContainer: fileContainer))
  }

  /// Forwards the tail `source` starts until `awaitStop` returns or throws, or `cancellation`
  /// reports the RPC cancelled, then cancels it.
  ///
  /// A tail has no natural end, so without the cancellation a server shutting down gracefully
  /// would drain it for the whole shutdown timeout: the request stream of a client that stays
  /// connected produces neither a stop nor an error.
  static func tail(
    cancellation: ServerContext.RPCCancellationHandle,
    send: @escaping @Sendable (Idb_TailResponse) throws -> Void,
    awaitStop: @escaping @Sendable () async throws -> Void,
    source: any TailStarting
  ) async throws {
    try await withRPCCancellation(cancellation) {
      try await forward(send: send, awaitStop: awaitStop, source: source)
    }
  }

  private static func forward(
    send: @escaping @Sendable (Idb_TailResponse) throws -> Void,
    awaitStop: @Sendable () async throws -> Void,
    source: any TailStarting
  ) async throws {
    let consumer = ResponseForwardingConsumer { data in
      try send(Idb_TailResponse.with { $0.data = data })
    }

    let tail = try await source.start(consumer: consumer)
    do {
      try await awaitStop()
    } catch {
      // A client that goes away without a stop ends the stream here, and nothing else would stop the tail.
      consumer.stopForwarding()
      try? await tail.cancel()
      throw error
    }
    try await tail.cancel()
    consumer.stopForwarding()
  }
}

/// The file in a container that a `tail` request names.
// SAFETY: holds the same non-Sendable executor the handler does; the executor is a thread-safe
// handle, as `RequestedLog` records.
// patternlint-disable-next-line unchecked-sendable
private struct RequestedTail: TailStarting, @unchecked Sendable {
  let commandExecutor: IDBCommandExecutor
  let path: String
  let fileContainer: String?

  func start(consumer: any DataConsumer) async throws -> any TailOperation {
    try await commandExecutor.withFileContainer(for: fileContainer) { container in
      try await container.tail(path, to: consumer)
    }
  }
}
