/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorCodeInjection
import FBSimulatorControl
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import os

struct InjectVideoMethodHandler {

  typealias Update = @Sendable ([String]) async throws -> Void

  struct ResolvedInput: Sendable {
    let back: URL
    let front: URL?
    let loop: Bool
  }

  static let maximumUploadedVideoBytes = 256 * 1024 * 1024

  let target: CompanionTarget
  let temporaryDirectory: TemporaryDirectory

  func handle(
    requestStream: RequestStreamReader<Idb_InjectVideoRequest>,
    responseStream: RPCWriter<Idb_InjectVideoResponse>,
    context: ServerContext
  ) async throws {
    // Resolved up front so the closure can hold it, and thrown only once the start request has arrived.
    let simulator = Result { try target.simulator() }
    do {
      try await Self.withVideoInjection(
        from: requestStream,
        temporaryDirectory: temporaryDirectory,
        cancellation: context.cancellation,
        validateTarget: { _ = try simulator.get() },
        send: { processes in
          try await responseStream.send(Idb_InjectVideoResponse.with { $0.processes = processes })
        }
      ) { input, onUpdate in
        try await simulator.get().videoInjection.inject(
          back: input.back,
          front: input.front,
          loop: input.loop,
          onUpdate: onUpdate)
      }
    } catch let error as VideoInjectionError {
      throw Self.rpcError(for: error)
    } catch let error as IDBCommandError {
      if let rpcError = Self.rpcError(for: error) {
        throw rpcError
      }
      throw error
    }
  }

  /// Runs `inject` from a local `start` or a remote `start_upload` sequence until it returns by
  /// itself, or the client sends its next request or ends its stream, either of which stops it
  /// without an error.
  static func withVideoInjection(
    from requestStream: RequestStreamReader<Idb_InjectVideoRequest>,
    temporaryDirectory: TemporaryDirectory,
    cancellation: ServerContext.RPCCancellationHandle,
    maximumUploadedBytes: Int = maximumUploadedVideoBytes,
    validateTarget: @escaping @Sendable () throws -> Void = {},
    send: @escaping Update,
    _ inject: @escaping @Sendable (ResolvedInput, Update) async throws -> Void
  ) async throws {
    try await withRPCCancellation(cancellation) {
      let first = try await requestStream.requiredNext()
      switch first.control {
      case let .start(start):
        guard !start.backPath.isEmpty else {
          throw RPCError(code: .invalidArgument, message: "Video injection requires a back_path")
        }
        try validateTarget()
        let input = ResolvedInput(
          back: URL(fileURLWithPath: start.backPath),
          front: start.frontPath.isEmpty ? nil : URL(fileURLWithPath: start.frontPath),
          loop: start.loop)
        try await runInjection(input: input, from: requestStream, send: send, inject)
      case let .startUpload(upload):
        try validateUploadHeader(upload)
        try validateTarget()
        try await temporaryDirectory.withTemporaryDirectory { directory in
          guard
            let input = try await receiveUpload(
              upload,
              from: requestStream,
              into: directory,
              maximumBytes: maximumUploadedBytes)
          else {
            // Stopped cleanly by the client before upload completed.
            return
          }
          try await runInjection(input: input, from: requestStream, send: send, inject)
        }
      case .stop, .chunk, .uploadComplete, nil:
        throw RPCError(
          code: .failedPrecondition,
          message: "Video injection requires start or start_upload as the first request")
      }
    }
  }

  private static func runInjection(
    input: ResolvedInput,
    from requestStream: RequestStreamReader<Idb_InjectVideoRequest>,
    send: @escaping Update,
    _ inject: @escaping @Sendable (ResolvedInput, Update) async throws -> Void
  ) async throws {
    let injection = Task { try await inject(input, send) }
    // Not awaited: the request stream may stay open after an injection that ended by itself.
    let stop = Task {
      _ = try? await requestStream.next()
      injection.cancel()
    }
    defer { stop.cancel() }
    do {
      try await withTaskCancellationHandler {
        try await injection.value
      } onCancel: {
        injection.cancel()
      }
    } catch is CancellationError where !Task.isCancelled {
      // Stopped by the client.
    }
  }

  private static func validateUploadHeader(_ upload: Idb_InjectVideoRequest.StartUpload) throws {
    guard isValidExtension(upload.backExtension) else {
      throw RPCError(
        code: .invalidArgument,
        message: "Video injection back_extension must be alphanumeric: \(upload.backExtension)")
    }
    if upload.includeFront {
      guard isValidExtension(upload.frontExtension) else {
        throw RPCError(
          code: .invalidArgument,
          message: "Video injection front_extension must be alphanumeric: \(upload.frontExtension)")
      }
    } else if !upload.frontExtension.isEmpty {
      throw RPCError(
        code: .invalidArgument,
        message: "Video injection front_extension must be empty when include_front is false")
    }
  }

  private static func isValidExtension(_ value: String) -> Bool {
    guard !value.isEmpty else { return true }
    guard value.count <= 16 else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
    }
  }

  private static func stagedFileURL(in directory: URL, stem: String, fileExtension: String) -> URL {
    let filename = fileExtension.isEmpty ? stem : "\(stem).\(fileExtension)"
    return directory.appendingPathComponent(filename)
  }

  private static func receiveUpload(
    _ upload: Idb_InjectVideoRequest.StartUpload,
    from requestStream: RequestStreamReader<Idb_InjectVideoRequest>,
    into directory: URL,
    maximumBytes: Int
  ) async throws -> ResolvedInput? {
    let ioQueue = DispatchQueue(label: "com.facebook.idb.inject_video.staging")
    let backURL = stagedFileURL(in: directory, stem: "back", fileExtension: upload.backExtension)
    let frontURL =
      upload.includeFront
      ? stagedFileURL(in: directory, stem: "front", fileExtension: upload.frontExtension)
      : nil
    let backFile = try await StagedVideoFile.open(at: backURL, on: ioQueue)
    let frontFile: StagedVideoFile?
    do {
      frontFile = try await frontURL.asyncMap { try await StagedVideoFile.open(at: $0, on: ioQueue) }
    } catch {
      backFile.closeBestEffort()
      throw error
    }
    defer {
      backFile.closeBestEffort()
      frontFile?.closeBestEffort()
    }

    var backBytes = 0
    var frontBytes = 0
    var completed = false

    while let request = try await requestStream.next() {
      try Task.checkCancellation()
      switch request.control {
      case let .chunk(chunk):
        switch chunk.camera {
        case .back:
          guard chunk.data.count <= maximumBytes - backBytes else {
            throw payloadTooLarge(maximumBytes: maximumBytes)
          }
          try await backFile.write(chunk.data)
          backBytes += chunk.data.count
        case .front:
          guard let frontFile else {
            throw RPCError(
              code: .invalidArgument,
              message: "Video injection received a front camera chunk when include_front is false")
          }
          guard chunk.data.count <= maximumBytes - frontBytes else {
            throw payloadTooLarge(maximumBytes: maximumBytes)
          }
          try await frontFile.write(chunk.data)
          frontBytes += chunk.data.count
        case .unspecified, .UNRECOGNIZED:
          throw RPCError(
            code: .invalidArgument,
            message: "Video injection chunk must specify back or front camera")
        }
      case .uploadComplete:
        completed = true
      case .stop:
        return nil
      case .start, .startUpload, nil:
        throw RPCError(
          code: .invalidArgument,
          message: "Video injection expects chunk or upload_complete frames during upload")
      }
      if completed {
        break
      }
    }

    try await backFile.close()
    if let frontFile {
      try await frontFile.close()
    }

    guard completed else {
      throw RPCError(
        code: .invalidArgument,
        message: "Video injection upload ended before upload_complete")
    }
    guard backBytes > 0 else {
      throw RPCError(
        code: .invalidArgument,
        message: "Video injection upload contained no back video data")
    }
    if frontURL != nil, frontBytes == 0 {
      throw RPCError(
        code: .invalidArgument,
        message: "Video injection upload contained no front video data")
    }

    return ResolvedInput(back: backURL, front: frontURL, loop: upload.loop)
  }

  private static func payloadTooLarge(maximumBytes: Int) -> RPCError {
    RPCError(
      code: .invalidArgument,
      message: "Video injection input exceeds the \(maximumBytes)-byte limit")
  }

  static func rpcError(for error: VideoInjectionError) -> RPCError {
    let code: RPCError.Code
    switch error {
    case .inputUnreadable, .noVideoTrack:
      code = .invalidArgument
    case .unsupportedPlatform, .alreadyRunning, .failedInGuest:
      code = .failedPrecondition
    case .socketUnavailable, .stagingFailed:
      code = .internalError
    @unknown default:
      code = .internalError
    }
    return RPCError(code: code, message: error.localizedDescription)
  }

  static func rpcError(for error: IDBCommandError) -> RPCError? {
    guard case .notASimulator = error else {
      return nil
    }
    return RPCError(code: .failedPrecondition, message: error.localizedDescription)
  }
}

/// Runs synchronous file staging off the Swift concurrency cooperative pool.
private final class StagedVideoFile: Sendable {
  private let path: String
  private let queue: DispatchQueue
  private let handle: OSAllocatedUnfairLock<FileHandle?>

  private init(path: String, queue: DispatchQueue, handle: FileHandle) {
    self.path = path
    self.queue = queue
    self.handle = OSAllocatedUnfairLock(initialState: handle)
  }

  deinit {
    closeBestEffort()
  }

  static func open(at url: URL, on queue: DispatchQueue) async throws -> StagedVideoFile {
    let path = url.path
    let opened: FileHandle = try await run(on: queue) {
      guard FileManager.default.createFile(atPath: path, contents: nil) else {
        throw RPCError(code: .internalError, message: "Could not create staged video file at \(path)")
      }
      do {
        return try FileHandle(forWritingTo: url)
      } catch {
        throw RPCError(
          code: .internalError,
          message: "Could not open staged video file at \(path): \(error.localizedDescription)")
      }
    }
    return StagedVideoFile(path: path, queue: queue, handle: opened)
  }

  func write(_ data: Data) async throws {
    guard !data.isEmpty else { return }
    let path = path
    let handle = handle
    try await Self.run(on: queue) {
      guard let open = handle.withLock({ $0 }) else {
        throw RPCError(code: .internalError, message: "Staged video file is closed: \(path)")
      }
      do {
        try open.write(contentsOf: data)
      } catch {
        throw RPCError(
          code: .internalError,
          message: "Could not write staged video file at \(path): \(error.localizedDescription)")
      }
    }
  }

  func close() async throws {
    let path = path
    let handle = handle
    try await Self.run(on: queue) {
      guard
        let open = handle.withLock({ value -> FileHandle? in
          let current = value
          value = nil
          return current
        })
      else {
        return
      }
      do {
        try open.close()
      } catch {
        throw RPCError(
          code: .internalError,
          message: "Could not close staged video file at \(path): \(error.localizedDescription)")
      }
    }
  }

  func closeBestEffort() {
    let open = handle.withLock { value -> FileHandle? in
      let current = value
      value = nil
      return current
    }
    if let open {
      queue.async { try? open.close() }
    }
  }

  private static func run<T: Sendable>(
    on queue: DispatchQueue,
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        do {
          continuation.resume(returning: try work())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

private extension Optional {
  func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
    guard let value = self else { return nil }
    return try await transform(value)
  }
}
