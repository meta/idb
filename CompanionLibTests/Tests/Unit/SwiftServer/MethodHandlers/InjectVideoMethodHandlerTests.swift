/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
@preconcurrency import FBControlCore
import FBSimulatorCodeInjection
import FBSimulatorControl
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing
import os

@Suite
final class InjectVideoMethodHandlerTests {
  private typealias Requests = AsyncThrowingStream<Idb_InjectVideoRequest, any Error>

  private let temporaryDirectory = TemporaryDirectory(logger: ControlCoreGlobalConfiguration.defaultLogger)

  deinit { temporaryDirectory.cleanOnExit() }

  @Test
  func mapsVideoFailuresToClientStatuses() {
    let unreadable = VideoInjectionError.inputUnreadable(path: "/tmp/missing.mov", reason: "No such file.")
    #expect(InjectVideoMethodHandler.rpcError(for: unreadable).code == .invalidArgument)
    #expect(InjectVideoMethodHandler.rpcError(for: .noVideoTrack(path: "/tmp/a.txt", reason: nil)).code == .invalidArgument)
    #expect(InjectVideoMethodHandler.rpcError(for: .alreadyRunning(udid: "simulator")).code == .failedPrecondition)
    #expect(
      InjectVideoMethodHandler.rpcError(for: .failedInGuest(udid: "simulator", process: "App", reason: nil)).code
        == .failedPrecondition)
    #expect(InjectVideoMethodHandler.rpcError(for: .stagingFailed(path: "/tmp/x", reason: "full")).code == .internalError)
    #expect(
      InjectVideoMethodHandler.rpcError(for: IDBCommandError.notASimulator(targetDescription: "physical device"))?.code
        == .failedPrecondition)
    #expect(InjectVideoMethodHandler.rpcError(for: IDBCommandError.invalidURL(urlString: "not a URL")) == nil)
  }

  @Test
  func stopEndsTheInjectionAfterItsUpdates() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(start(back: "/tmp/back.mov", front: "/tmp/front.mov", loop: true))
    let injection = RunningInjection()
    let stream = Self.reader(requests)
    let temporaryDirectory = temporaryDirectory
    async let result: Void = InjectVideoMethodHandler.withVideoInjection(
      from: stream,
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: injection.sent,
      injection.run)

    #expect(await injection.started.first { _ in true } == ["/tmp/back.mov", "/tmp/front.mov", "true"])
    continuation.yield(Idb_InjectVideoRequest.with { $0.stop = .init() })
    try await result
    #expect(await injection.cancelled.first { _ in true } == true)
    #expect(injection.updates == [[], ["Camera"]])
    continuation.finish()
  }

  @Test
  func endOfStreamEndsTheInjection() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(start(back: "/tmp/back.mov"))
    let injection = RunningInjection()
    let stream = Self.reader(requests)
    let temporaryDirectory = temporaryDirectory
    async let result: Void = InjectVideoMethodHandler.withVideoInjection(
      from: stream,
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: injection.sent,
      injection.run)

    #expect(await injection.started.first { _ in true } == ["/tmp/back.mov", "", "false"])
    continuation.finish()
    try await result
    #expect(await injection.cancelled.first { _ in true } == true)
  }

  @Test
  func rpcCancellationCancelsTheInjection() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(start(back: "/tmp/back.mov"))
    let cancellation = ServerContext.RPCCancellationHandle()
    let injection = RunningInjection()
    let stream = Self.reader(requests)
    let temporaryDirectory = temporaryDirectory
    async let result: Void = InjectVideoMethodHandler.withVideoInjection(
      from: stream,
      temporaryDirectory: temporaryDirectory,
      cancellation: cancellation,
      send: injection.sent,
      injection.run)

    _ = await injection.started.first { _ in true }
    cancellation.cancel()
    do {
      try await result
      Issue.record("RPC cancellation did not cancel the injection")
    } catch is CancellationError {
    }
    #expect(await injection.cancelled.first { _ in true } == true)
    continuation.finish()
  }

  @Test
  func returnsWhenTheInjectionEndsWithTheStreamStillOpen() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(start(back: "/tmp/back.mov"))
    try await InjectVideoMethodHandler.withVideoInjection(
      from: Self.reader(requests),
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: { _ in }
    ) { _, onUpdate in
      try await onUpdate([])
    }
    continuation.finish()
  }

  @Test
  func requiresAStartWithABackPathFirst() async {
    let cases: [([Idb_InjectVideoRequest], RPCError.Code)] = [
      ([], .failedPrecondition),
      ([Idb_InjectVideoRequest.with { $0.stop = .init() }], .failedPrecondition),
      ([chunk(.back, Data([1]))], .failedPrecondition),
      ([uploadComplete()], .failedPrecondition),
      ([start(back: "")], .invalidArgument),
    ]
    for (requests, code) in cases {
      let (stream, continuation) = Requests.makeStream()
      requests.forEach { continuation.yield($0) }
      continuation.finish()
      let error = await #expect(throws: RPCError.self) {
        try await InjectVideoMethodHandler.withVideoInjection(
          from: Self.reader(stream),
          temporaryDirectory: self.temporaryDirectory,
          cancellation: .init(),
          send: { _ in }
        ) { _, _ in
          Issue.record("An injection started without a valid start request")
        }
      }
      #expect(error?.code == code)
    }
  }

  @Test
  func injectionFailuresReachTheClient() async {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(start(back: "/tmp/notes.txt"))
    await #expect(throws: VideoInjectionError.self) {
      try await InjectVideoMethodHandler.withVideoInjection(
        from: Self.reader(requests),
        temporaryDirectory: self.temporaryDirectory,
        cancellation: .init(),
        send: { _ in }
      ) { input, _ in
        throw VideoInjectionError.noVideoTrack(path: input.back.path, reason: nil)
      }
    }
    continuation.finish()
  }

  @Test
  func remoteUploadStagesBackAndFrontVideosAndCleansUpAfterStop() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(startUpload(backExtension: "mp4", frontExtension: "mov", hasFront: true, loop: true))
    continuation.yield(chunk(.back, Data([1, 2])))
    continuation.yield(chunk(.back, Data([3, 4])))
    continuation.yield(chunk(.front, Data([5, 6])))
    continuation.yield(uploadComplete())

    let stagedPaths = OSAllocatedUnfairLock<(URL?, URL?)>(initialState: (nil, nil))
    let observedData = OSAllocatedUnfairLock<(Data?, Data?)>(initialState: (nil, nil))
    let (started, startedContinuation) = AsyncStream<Bool>.makeStream()
    let (cancelled, cancelledContinuation) = AsyncStream<Bool>.makeStream()

    let stream = Self.reader(requests)
    let temporaryDirectory = temporaryDirectory
    async let result: Void = InjectVideoMethodHandler.withVideoInjection(
      from: stream,
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: { _ in }
    ) { input, onUpdate in
      stagedPaths.withLock { $0 = (input.back, input.front) }
      let backBytes = try Data(contentsOf: input.back)
      let frontBytes = try input.front.map { try Data(contentsOf: $0) }
      observedData.withLock { $0 = (backBytes, frontBytes) }
      #expect(input.back.lastPathComponent == "back.mp4")
      #expect(input.front?.lastPathComponent == "front.mov")
      #expect(input.loop == true)
      try await onUpdate([])
      startedContinuation.yield(true)
      do {
        try await Task.sleep(for: .seconds(30))
      } catch is CancellationError {
        cancelledContinuation.yield(true)
        throw CancellationError()
      }
    }

    #expect(await started.first { _ in true } == true)
    let (backURL, frontURL) = stagedPaths.withLock { $0 }
    let stagedBack = try #require(backURL)
    let stagedFront = try #require(frontURL)
    #expect(FileManager.default.fileExists(atPath: stagedBack.path))
    #expect(FileManager.default.fileExists(atPath: stagedFront.path))

    continuation.yield(Idb_InjectVideoRequest.with { $0.stop = .init() })
    try await result
    #expect(await cancelled.first { _ in true } == true)
    let (backBytes, frontBytes) = observedData.withLock { $0 }
    #expect(backBytes == Data([1, 2, 3, 4]))
    #expect(frontBytes == Data([5, 6]))
    #expect(!FileManager.default.fileExists(atPath: stagedBack.path))
    #expect(!FileManager.default.fileExists(atPath: stagedFront.path))
    continuation.finish()
  }

  @Test
  func remoteUploadSupportsBackOnlyWithNoExtension() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(startUpload(backExtension: "", hasFront: false, loop: false))
    continuation.yield(chunk(.back, Data([9, 8, 7])))
    continuation.yield(uploadComplete())

    let observed = OSAllocatedUnfairLock<(String?, URL?, Data?)>(initialState: (nil, nil, nil))
    try await InjectVideoMethodHandler.withVideoInjection(
      from: Self.reader(requests),
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: { _ in }
    ) { input, _ in
      let bytes = try Data(contentsOf: input.back)
      observed.withLock { $0 = (input.back.lastPathComponent, input.front, bytes) }
      #expect(input.loop == false)
    }
    continuation.finish()

    let (name, front, bytes) = observed.withLock { $0 }
    #expect(name == "back")
    #expect(front == nil)
    #expect(bytes == Data([9, 8, 7]))
  }

  @Test
  func stopDuringRemoteUploadEndsCleanlyWithoutInjecting() async throws {
    let (requests, continuation) = Requests.makeStream()
    continuation.yield(startUpload(backExtension: "mp4", hasFront: false, loop: true))
    continuation.yield(chunk(.back, Data([1, 2, 3])))
    continuation.yield(Idb_InjectVideoRequest.with { $0.stop = .init() })
    continuation.finish()

    try await InjectVideoMethodHandler.withVideoInjection(
      from: Self.reader(requests),
      temporaryDirectory: temporaryDirectory,
      cancellation: .init(),
      send: { _ in }
    ) { _, _ in
      Issue.record("Injection started after stop during upload")
    }
  }

  @Test
  func rejectsInvalidRemoteUploads() async {
    let cases: [[Idb_InjectVideoRequest]] = [
      // Unsafe or invalid extensions
      [startUpload(backExtension: "../mp4", hasFront: false)],
      [startUpload(backExtension: ".mp4", hasFront: false)],
      [startUpload(backExtension: "a/b", hasFront: false)],
      [startUpload(backExtension: String(repeating: "a", count: 17), hasFront: false)],
      [startUpload(backExtension: "mp4", frontExtension: "mov", hasFront: false)],
      [startUpload(backExtension: "mp4", frontExtension: "../mov", hasFront: true)],
      // Front chunk without has_front
      [startUpload(backExtension: "mp4", hasFront: false), chunk(.front, Data([1])), uploadComplete()],
      // Unspecified camera
      [startUpload(backExtension: "mp4", hasFront: false), chunk(.unspecified, Data([1])), uploadComplete()],
      // Unexpected control frame during upload
      [startUpload(backExtension: "mp4", hasFront: false), start(back: "/tmp/a.mp4")],
      // EOF before upload_complete
      [startUpload(backExtension: "mp4", hasFront: false), chunk(.back, Data([1]))],
      // Empty back or front video
      [startUpload(backExtension: "mp4", hasFront: false), uploadComplete()],
      [startUpload(backExtension: "mp4", hasFront: true), chunk(.back, Data([1])), uploadComplete()],
      // Exceeds per-video size limit (16 bytes below)
      [startUpload(backExtension: "mp4", hasFront: false), chunk(.back, Data(count: 17)), uploadComplete()],
      [startUpload(backExtension: "mp4", hasFront: false), chunk(.back, Data(count: 10)), chunk(.back, Data(count: 7)), uploadComplete()],
      [startUpload(backExtension: "mp4", hasFront: true), chunk(.back, Data(count: 16)), chunk(.front, Data(count: 17)), uploadComplete()],
    ]
    for requests in cases {
      let (stream, continuation) = Requests.makeStream()
      requests.forEach { continuation.yield($0) }
      continuation.finish()
      let error = await #expect(throws: RPCError.self) {
        try await InjectVideoMethodHandler.withVideoInjection(
          from: Self.reader(stream),
          temporaryDirectory: self.temporaryDirectory,
          cancellation: .init(),
          maximumUploadedBytes: 16,
          send: { _ in }
        ) { _, _ in
          Issue.record("An invalid remote upload was accepted")
        }
      }
      #expect(error?.code == .invalidArgument)
    }
  }

  @Test
  func validatesTargetBeforeReceivingRemoteUploadChunks() async {
    let (stream, continuation) = Requests.makeStream()
    continuation.yield(startUpload(backExtension: "mp4", hasFront: false))
    // Never yields uploadComplete or closes stream: target validation must fail immediately.
    await #expect(throws: IDBCommandError.self) {
      try await InjectVideoMethodHandler.withVideoInjection(
        from: Self.reader(stream),
        temporaryDirectory: self.temporaryDirectory,
        cancellation: .init(),
        validateTarget: { throw IDBCommandError.notASimulator(targetDescription: "physical device") },
        send: { _ in }
      ) { _, _ in
        Issue.record("Injection started on non-simulator target")
      }
    }
    continuation.finish()
  }

  private func start(back: String, front: String = "", loop: Bool = false) -> Idb_InjectVideoRequest {
    Idb_InjectVideoRequest.with {
      $0.start = .with {
        $0.backPath = back
        $0.frontPath = front
        $0.loop = loop
      }
    }
  }

  private func startUpload(
    backExtension: String,
    frontExtension: String = "",
    hasFront: Bool = false,
    loop: Bool = false
  ) -> Idb_InjectVideoRequest {
    Idb_InjectVideoRequest.with {
      $0.startUpload = .with {
        $0.backExtension = backExtension
        $0.frontExtension = frontExtension
        $0.includeFront = hasFront
        $0.loop = loop
      }
    }
  }

  private func chunk(_ camera: Idb_InjectVideoRequest.Camera, _ data: Data) -> Idb_InjectVideoRequest {
    Idb_InjectVideoRequest.with {
      $0.chunk = .with {
        $0.camera = camera
        $0.data = data
      }
    }
  }

  private func uploadComplete() -> Idb_InjectVideoRequest {
    Idb_InjectVideoRequest.with {
      $0.uploadComplete = .init()
    }
  }

  private static func reader(_ stream: Requests) -> RequestStreamReader<Idb_InjectVideoRequest> {
    RequestStreamReader(RPCAsyncSequence(wrapping: stream))
  }
}

/// An injection that sends two updates and then runs until it is cancelled.
private final class RunningInjection: Sendable {
  private let sentUpdates = OSAllocatedUnfairLock<[[String]]>(initialState: [])
  let started: AsyncStream<[String]>
  let cancelled: AsyncStream<Bool>
  private let startedContinuation: AsyncStream<[String]>.Continuation
  private let cancelledContinuation: AsyncStream<Bool>.Continuation

  init() {
    (started, startedContinuation) = AsyncStream.makeStream()
    (cancelled, cancelledContinuation) = AsyncStream.makeStream()
  }

  var updates: [[String]] {
    sentUpdates.withLock { $0 }
  }

  var sent: InjectVideoMethodHandler.Update {
    { [sentUpdates] processes in sentUpdates.withLock { $0.append(processes) } }
  }

  var run: @Sendable (InjectVideoMethodHandler.ResolvedInput, InjectVideoMethodHandler.Update) async throws -> Void {
    { [self] input, onUpdate in
      try await onUpdate([])
      try await onUpdate(["Camera"])
      startedContinuation.yield([input.back.path, input.front?.path ?? "", String(input.loop)])
      do {
        try await Task.sleep(for: .seconds(30))
      } catch is CancellationError {
        cancelledContinuation.yield(true)
        throw CancellationError()
      }
    }
  }
}
