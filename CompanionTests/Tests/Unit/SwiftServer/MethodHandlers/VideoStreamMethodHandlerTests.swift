/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBControlCore
import FBVideoCore
import GRPCCore
import XCTest

private final class ScriptedVideoStreamOperation: VideoStreamOperation, @unchecked Sendable {
  private let lock = NSLock()
  private var stops = 0
  private var stoppedFlag = false
  let completesOnItsOwn: Bool
  let onStop: @Sendable () -> Void

  init(completesOnItsOwn: Bool = false, onStop: @escaping @Sendable () -> Void = {}) {
    self.completesOnItsOwn = completesOnItsOwn
    self.onStop = onStop
  }

  var stopCount: Int {
    lock.withLock { stops }
  }

  func startStreaming(_ consumer: any DataConsumer) async throws {}

  func stopStreaming() async throws {
    lock.withLock {
      stops += 1
      stoppedFlag = true
    }
    onStop()
  }

  func awaitCompletion() async throws {
    if completesOnItsOwn {
      try await Task.sleep(nanoseconds: 50_000_000)
      lock.withLock { stoppedFlag = true }
      return
    }
    while true {
      let done = lock.withLock { stoppedFlag }
      if done {
        return
      }
      try Task.checkCancellation()
      try await Task.sleep(nanoseconds: 5_000_000)
    }
  }
}

private final class FlagBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  func set(_ newValue: Bool) { lock.withLock { value = newValue } }
  var get: Bool { lock.withLock { value } }
}

final class VideoStreamMethodHandlerTests: XCTestCase {

  func testClientStopStopsStreamOnce() async throws {
    let video = ScriptedVideoStreamOperation()
    let clientWatchCancelled = FlagBox()
    let logger = ControlCoreGlobalConfiguration.defaultLogger
    try await VideoStreamMethodHandler.runStream(
      cancellation: ServerContext.RPCCancellationHandle(),
      videoStream: video,
      logger: logger,
      awaitClientStop: {
        defer { clientWatchCancelled.set(true) }
        try await Task.sleep(nanoseconds: 50_000_000)
      })
    XCTAssertEqual(video.stopCount, 1)
    XCTAssertTrue(clientWatchCancelled.get)
  }

  func testStreamEndingOnItsOwnCancelsClientWatchAndStops() async throws {
    let video = ScriptedVideoStreamOperation(completesOnItsOwn: true)
    let clientWatchCancelled = FlagBox()
    let logger = ControlCoreGlobalConfiguration.defaultLogger
    try await VideoStreamMethodHandler.runStream(
      cancellation: ServerContext.RPCCancellationHandle(),
      videoStream: video,
      logger: logger,
      awaitClientStop: {
        do {
          try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch {
          clientWatchCancelled.set(true)
          throw error
        }
      })
    XCTAssertEqual(video.stopCount, 1)
    XCTAssertTrue(clientWatchCancelled.get)
  }

  // gRPC reports a client going away through the RPC's cancellation handle, not by cancelling the
  // handler's task, and the request stream may never yield another message on disconnect.
  func testClientGoingAwayStopsStreamEvenWhenRequestStreamStaysSilent() async throws {
    let started = expectation(description: "client watch started")
    let stopped = expectation(description: "video stream stopped")
    let cancellation = ServerContext.RPCCancellationHandle()
    let video = ScriptedVideoStreamOperation(onStop: { stopped.fulfill() })
    let logger = ControlCoreGlobalConfiguration.defaultLogger

    let call = Task {
      try await VideoStreamMethodHandler.runStream(
        cancellation: cancellation,
        videoStream: video,
        logger: logger,
        awaitClientStop: {
          started.fulfill()
          // Never yields and never checks stream messages; only task cancellation can end it.
          try await Task.sleep(nanoseconds: 60_000_000_000)
        })
    }

    await fulfillment(of: [started], timeout: 5)
    cancellation.cancel()
    await fulfillment(of: [stopped], timeout: 2)
    do {
      try await call.value
      XCTFail("the video stream call outlived its RPC cancellation")
    } catch is CancellationError {}
    XCTAssertGreaterThanOrEqual(video.stopCount, 1)
  }

  func testClientStreamThrowingStopsVideoStreamAndRethrows() async throws {
    struct ClientWatchFailed: Error {}
    let stopped = expectation(description: "video stream stopped")
    let video = ScriptedVideoStreamOperation(onStop: { stopped.fulfill() })
    let logger = ControlCoreGlobalConfiguration.defaultLogger

    do {
      try await VideoStreamMethodHandler.runStream(
        cancellation: ServerContext.RPCCancellationHandle(),
        videoStream: video,
        logger: logger,
        awaitClientStop: {
          try await Task.sleep(nanoseconds: 30_000_000)
          throw ClientWatchFailed()
        })
      XCTFail("expected the client watch failure to be rethrown")
    } catch is ClientWatchFailed {}
    await fulfillment(of: [stopped], timeout: 2)
    XCTAssertEqual(video.stopCount, 1)
  }

  func testCancellingCallerTaskStopsVideoStream() async throws {
    let started = expectation(description: "client watch started")
    let stopped = expectation(description: "video stream stopped")
    let video = ScriptedVideoStreamOperation(onStop: { stopped.fulfill() })
    let logger = ControlCoreGlobalConfiguration.defaultLogger

    let call = Task {
      try await VideoStreamMethodHandler.runStream(
        cancellation: ServerContext.RPCCancellationHandle(),
        videoStream: video,
        logger: logger,
        awaitClientStop: {
          started.fulfill()
          try await Task.sleep(nanoseconds: 60_000_000_000)
        })
    }
    await fulfillment(of: [started], timeout: 5)
    call.cancel()
    await fulfillment(of: [stopped], timeout: 2)
    _ = try? await call.value
    XCTAssertGreaterThanOrEqual(video.stopCount, 1)
  }
}
