/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorControl
import FBVideoCore
import GRPCCore
import IDBConcurrency
import IDBGRPCSwift
import SwiftProtobuf

struct VideoStreamMethodHandler {

  let target: CompanionTarget
  let targetLogger: any ControlCoreLogger
  let commandExecutor: IDBCommandExecutor

  func handle(requestStream: RequestStreamReader<Idb_VideoStreamRequest>, responseStream: RPCWriter<Idb_VideoStreamResponse>, context: ServerContext) async throws {
    guard case let .start(start) = try await requestStream.requiredNext().control
    else { throw RPCError(code: .failedPrecondition, message: "Expected start control") }

    let videoStream = try await startVideoStream(request: start, responseStream: responseStream)
    try await Self.runStream(
      cancellation: context.cancellation,
      videoStream: videoStream,
      logger: targetLogger,
      awaitClientStop: {
        for try await request in requestStream {
          switch request.control {
          case .start:
            throw RPCError(code: .failedPrecondition, message: "Video streaming already started")
          case .stop:
            return
          case .none:
            throw RPCError(code: .invalidArgument, message: "Client should not close request stream explicitly, send `stop` frame first")
          }
        }
      })
    targetLogger.log("The video stream is terminated")
  }

  /// Runs a started `videoStream` until the client stops it, the stream ends on its own, or `cancellation`
  /// reports the RPC cancelled (as it does when the client goes away). Always stops `videoStream` before
  /// returning or rethrowing: leaving a stream running after its RPC ends keeps its encoder, framebuffer
  /// consumer and cadence loop alive for the life of the companion.
  static func runStream(
    cancellation: ServerContext.RPCCancellationHandle,
    videoStream: any VideoStreamOperation,
    logger: any ControlCoreLogger,
    awaitClientStop: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await withRPCCancellation(cancellation) {
      let observeClientStop = Task<Void, any Error> { try await awaitClientStop() }
      let observeVideoStreamStop = Task<Void, any Error> { try await videoStream.awaitCompletion() }
      let outcome: Result<Void, any Error>
      do {
        try await Task.select(observeClientStop, observeVideoStreamStop).value
        outcome = .success(())
      } catch {
        outcome = .failure(error)
      }
      // Cancel and join both observers before leaving: RequestStreamReader forbids overlapping
      // reads from two tasks, and a loser left running would keep referencing the stream. Awaiting
      // Task.result suspends until each task finishes even when the caller itself is cancelled.
      observeClientStop.cancel()
      observeVideoStreamStop.cancel()
      _ = await observeClientStop.result
      _ = await observeVideoStreamStop.result
      switch outcome {
      case .success:
        try await stop(videoStream)
      case .failure(let error):
        try? await stop(videoStream)
        logger.error().log("Stopped video stream after its RPC ended early")
        throw error
      }
    }
  }

  private static func stop(_ videoStream: any VideoStreamOperation) async throws {
    // Stop in a fresh task so a cancelled caller still joins teardown to completion; stopStreaming()
    // is idempotent once the stream is stopped.
    try await Task { try await videoStream.stopStreaming() }.value
  }

  private func startVideoStream(request start: Idb_VideoStreamRequest.Start, responseStream: RPCWriter<Idb_VideoStreamResponse>) async throws -> any VideoStreamOperation {
    let consumer: any DataConsumer

    if start.filePath.isEmpty {
      let responseWriter = FIFOStreamWriter(stream: responseStream)

      consumer = ResponseForwardingConsumer { data in
        try responseWriter.send(Idb_VideoStreamResponse.with { $0.payload.data = data })
      }
    } else {
      consumer = try FileWriter.syncWriter(forFilePath: start.filePath)
    }

    return try await target.videoStream.create(
      configuration: VideoStreamRequestTranslation.configuration(from: start), to: consumer)
  }
}
