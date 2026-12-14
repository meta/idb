/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBControlCore
import Foundation
import GRPCCore
import IDBGRPCSwift
import Testing

private final class ScriptedTail: TailOperation, @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  var wasCancelled: Bool { lock.withLock { cancelled } }

  func cancel() async throws {
    lock.withLock { cancelled = true }
  }
}

private struct StreamEnded: Error {}

private struct SendFailed: Error {}

private final class ForwardedData: @unchecked Sendable {
  private let lock = NSLock()
  private var sent: [Data] = []
  private var _consumer: (any DataConsumer)?

  var all: [Data] { lock.withLock { sent } }
  var consumer: any DataConsumer { lock.withLock { _consumer! } }

  func record(_ data: Data) { lock.withLock { sent.append(data) } }
  func capture(_ consumer: any DataConsumer) { lock.withLock { _consumer = consumer } }
}

/// Captures the consumer, writes `output` to it, then hands back `tail`.
private struct ScriptedTailStart: TailStarting {
  var tail = ScriptedTail()
  var output: [String] = []
  var capture: ForwardedData?

  func start(consumer: any DataConsumer) async throws -> any TailOperation {
    capture?.capture(consumer)
    for chunk in output {
      consumer.consumeData(Data(chunk.utf8))
    }
    return tail
  }
}

@Suite
struct TailMethodHandlerTests {

  @Test
  func aStopCancelsTheTail() async throws {
    let tail = ScriptedTail()
    try await TailMethodHandler.tail(cancellation: ServerContext.RPCCancellationHandle(), send: { _ in }, awaitStop: {}, source: ScriptedTailStart(tail: tail))
    #expect(tail.wasCancelled)
  }

  @Test
  func aStreamEndingWithoutAStopFailsTheCall() async throws {
    let tail = ScriptedTail()
    do {
      try await TailMethodHandler.tail(cancellation: ServerContext.RPCCancellationHandle(), send: { _ in }, awaitStop: { throw StreamEnded() }, source: ScriptedTailStart(tail: tail))
      Issue.record("the call outlived its request stream")
    } catch is StreamEnded {}
    #expect(tail.wasCancelled)
  }

  @Test
  func eachChunkIsForwardedInOrder() async throws {
    let forwarded = ForwardedData()
    try await TailMethodHandler.tail(
      cancellation: ServerContext.RPCCancellationHandle(),
      send: { forwarded.record($0.data) },
      awaitStop: { forwarded.consumer.consumeEndOfFile() },
      source: ScriptedTailStart(output: ["a", "b"], capture: forwarded))
    #expect(forwarded.all == [Data("a".utf8), Data("b".utf8)])
  }

  @Test
  func aFailedSendStopsForwarding() async throws {
    let attempted = ForwardedData()
    try await TailMethodHandler.tail(
      cancellation: ServerContext.RPCCancellationHandle(),
      send: {
        attempted.record($0.data)
        throw SendFailed()
      },
      awaitStop: { attempted.consumer.consumeEndOfFile() },
      source: ScriptedTailStart(output: ["a", "b"], capture: attempted))
    #expect(attempted.all == [Data("a".utf8)])
  }

  @Test
  func dataConsumedAfterTheStopIsNotForwarded() async throws {
    let forwarded = ForwardedData()
    try await TailMethodHandler.tail(
      cancellation: ServerContext.RPCCancellationHandle(),
      send: { forwarded.record($0.data) },
      awaitStop: {},
      source: ScriptedTailStart(capture: forwarded))
    forwarded.consumer.consumeData(Data("late".utf8))
    forwarded.consumer.consumeEndOfFile()
    #expect(forwarded.all == [])
  }

  // A tail has no natural end and a connected client's request stream stays silent, so the
  // RPC's cancellation -- a client going away, or the server shutting down -- is the only
  // thing that can end it.
  @Test
  func cancellationCancelsTheTail() async throws {
    let tail = ScriptedTail()
    let cancellation = ServerContext.RPCCancellationHandle()
    let (waiting, continuation) = AsyncStream<Void>.makeStream()
    let call = Task {
      try await TailMethodHandler.tail(
        cancellation: cancellation, send: { _ in },
        awaitStop: {
          continuation.yield(())
          try await Task.sleep(nanoseconds: 60_000_000_000)
        },
        source: ScriptedTailStart(tail: tail))
    }
    var iterator = waiting.makeAsyncIterator()
    _ = await iterator.next()
    cancellation.cancel()
    do {
      try await call.value
      Issue.record("the call outlived its cancellation")
    } catch is CancellationError {}
    #expect(tail.wasCancelled)
  }
}
