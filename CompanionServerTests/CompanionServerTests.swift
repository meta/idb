/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CompanionDiscovery
@testable import CompanionServer
import Darwin
import Foundation
import Testing
import os

/// Exercises the companion server end to end over a real Unix domain socket:
/// binding, registering in the v2 registry, accepting connections, receiving a
/// JSON-RPC request, and tearing down on close.
@Suite
struct CompanionServerTests {
  @Test
  func bindsRegistersAcceptsAndCloses() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let expectedPath = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      let server = CompanionServer(udid: udid, version: .v2, registry: registry)
      defer { unlink(expectedPath) }

      let info = try await server.start()
      #expect(info.udid == udid)
      #expect(info.address == .domainSocket(path: expectedPath))
      #expect(info.pid == ProcessInfo.processInfo.processIdentifier)

      // It registered itself in the v2 registry...
      #expect(try registry.companions().map(\.udid) == [udid])
      // ...and is actually listening (the discovery liveness probe connects).
      #expect(CompanionConnectivity.isDomainSocketBound(path: expectedPath))

      try await server.close()

      // Closing deregisters and removes the socket, so it is no longer reachable.
      #expect(try registry.companions().isEmpty)
      #expect(!CompanionConnectivity.isDomainSocketBound(path: expectedPath))
    }
  }

  @Test
  func receivesSentJSONRPCRequest() async throws {
    try await withTemporaryRegistry { registry in
      let recorder = RequestRecorder()
      let udid = uniqueUDID()
      let expectedPath = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      let server = CompanionServer(
        udid: udid, version: .v2, registry: registry,
        onRequest: { request in
          recorder.record(request)
          return nil
        })
      defer { unlink(expectedPath) }

      _ = try await server.start()

      let fd = connect(toSocketPath: expectedPath)
      defer { close(fd) }
      writeLine(#"{"jsonrpc":"2.0","method":"ping","params":{"x":1},"id":7}"#, to: fd)

      try await waitUntil { recorder.count == 1 }

      let received = recorder.requests.first
      #expect(received?.method == "ping")
      #expect(received?.jsonrpc == "2.0")
      #expect(received?.id == .number(7))
      #expect(received?.params == .object(["x": .number(1)]))

      try await server.close()
    }
  }

  @Test
  func returnsResponseToClient() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let path = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      let server = CompanionServer(
        udid: udid, version: .v2, registry: registry,
        onRequest: { request in
          JSONRPCResponse(id: request.id, result: .object(["echo": .string(request.method)]))
        })
      defer { unlink(path) }

      _ = try await server.start()

      let fd = connect(toSocketPath: path)
      defer { close(fd) }
      writeLine(#"{"jsonrpc":"2.0","method":"ping","id":7}"#, to: fd)
      let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: readResponse(fd))
      #expect(decoded.id == .number(7))
      #expect(decoded.result == .object(["echo": .string("ping")]))

      try await server.close()
    }
  }

  // MARK: - Idle shutdown

  @Test
  func shutsDownWhenIdle() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let path = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      let server = CompanionServer(udid: udid, version: .v2, idleShutdownTime: 0.3, registry: registry)
      defer { unlink(path) }

      _ = try await server.start()
      #expect(CompanionConnectivity.isDomainSocketBound(path: path))

      // With no requests, the server closes itself, so the socket stops accepting.
      // (Probing with isDomainSocketBound connects without sending, which is not
      // counted as activity, so it does not keep resetting the idle timer.)
      try await waitUntil { !CompanionConnectivity.isDomainSocketBound(path: path) }
      #expect(!CompanionConnectivity.isDomainSocketBound(path: path))

      try await server.close()
    }
  }

  @Test
  func activityResetsIdleTimer() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let path = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      // Generous window so wall-clock jitter on a loaded machine can't fire it
      // early: requests arrive every ~0.2s, far inside the 2s window.
      let server = CompanionServer(udid: udid, version: .v2, idleShutdownTime: 2.0, registry: registry)
      defer { unlink(path) }

      _ = try await server.start()

      // Send a request every ~0.2s for ~1s; each one resets the timer, so the
      // server must still be up afterwards.
      for _ in 0..<5 {
        sendActivity(toSocketPath: path)
        try await Task.sleep(nanoseconds: 200_000_000)
      }
      #expect(CompanionConnectivity.isDomainSocketBound(path: path))

      // Once it goes quiet, it shuts down.
      try await waitUntil(timeout: 8) { !CompanionConnectivity.isDomainSocketBound(path: path) }
      #expect(!CompanionConnectivity.isDomainSocketBound(path: path))

      try await server.close()
    }
  }

  @Test
  func idleTimerPausedWhileProcessing() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let path = CompanionPaths(version: .v2).companionSocketPath(forUDID: udid)
      // The handler sleeps far longer than the idle timeout, so the timer must be
      // paused for the whole time the request is in flight, then restart after.
      let server = CompanionServer(
        udid: udid, version: .v2, idleShutdownTime: 0.5, registry: registry,
        onRequest: { _ in
          try? await Task.sleep(nanoseconds: 2_000_000_000)
          return nil
        })
      defer { unlink(path) }

      _ = try await server.start()

      // Send the request in the background (sendActivity blocks reading the reply
      // until the 2s handler finishes), then confirm the server is still up at 1s —
      // well past the 0.5s idle timeout — because the in-flight request paused it.
      let sender = Task.detached { sendActivity(toSocketPath: path) }
      try await Task.sleep(nanoseconds: 1_000_000_000)
      #expect(CompanionConnectivity.isDomainSocketBound(path: path))

      // After the request finishes (~2s) the timer restarts and it shuts down.
      _ = await sender.value
      try await waitUntil(timeout: 6) { !CompanionConnectivity.isDomainSocketBound(path: path) }
      #expect(!CompanionConnectivity.isDomainSocketBound(path: path))

      try await server.close()
    }
  }

  // MARK: - TCP

  @Test
  func tcpBindsResolvesPortRoundTripsAndIsNotRegistered() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let server = CompanionServer(
        udid: udid, version: .v2,
        listen: .tcp(host: "127.0.0.1", port: 0, tls: .disabled),
        registry: registry,
        onRequest: { request in
          JSONRPCResponse(id: request.id, result: .object(["echo": .string(request.method)]))
        })

      let info = try await server.start()
      guard case let .tcp(host, port) = info.address else {
        Issue.record("expected a .tcp address, got \(info.address)")
        try await server.close()
        return
      }
      #expect(host == "127.0.0.1")
      #expect(port > 0) // the ephemeral bind (port 0) resolved to the actual port

      // A TCP companion is reached by explicit address, so it is not registered.
      #expect(try registry.companions().isEmpty)

      let fd = connect(toHost: host, port: port)
      defer { close(fd) }
      writeLine(#"{"jsonrpc":"2.0","method":"ping","id":7}"#, to: fd)
      let decoded = try JSONDecoder().decode(JSONRPCResponse.self, from: readResponse(fd))
      #expect(decoded.id == .number(7))
      #expect(decoded.result == .object(["echo": .string("ping")]))

      // close() leaves the registry untouched for a TCP server (nothing to remove).
      try await server.close()
      #expect(try registry.companions().isEmpty)
    }
  }

  @Test
  func tcpWithUnreadableTLSCertFailsToStart() async throws {
    try await withTemporaryRegistry { registry in
      let udid = uniqueUDID()
      let missingCertPath = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("nonexistent_\(UUID().uuidString).pem")
      let server = CompanionServer(
        udid: udid, version: .v2,
        listen: .tcp(host: "127.0.0.1", port: 0, tls: .certificate(path: missingCertPath)),
        registry: registry)

      do {
        _ = try await server.start()
        Issue.record("expected start() to throw for an unreadable TLS certificate")
      } catch let error as CompanionServerError {
        guard case .tlsCertificateLoadFailed = error else {
          Issue.record("expected .tlsCertificateLoadFailed, got \(error)")
          try await server.close()
          return
        }
      }
      // A failed start registers nothing; close() shuts down the event loop group.
      #expect(try registry.companions().isEmpty)
      try await server.close()
    }
  }

  // MARK: - Helpers

  private func uniqueUDID() -> String {
    "TEST-\(UUID().uuidString)"
  }

  /// Runs `body` with a registry backed by an isolated temporary state file, so
  /// nothing touches the real `/tmp/idb2/state`.
  private func withTemporaryRegistry(_ body: (CompanionRegistry) async throws -> Void) async throws {
    let directory = (NSTemporaryDirectory() as NSString)
      .appendingPathComponent("companion_server_tests_\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let statePath = (directory as NSString).appendingPathComponent("state")
    try await body(CompanionRegistry(stateFilePath: statePath))
  }

  /// Polls `condition` until it holds or `timeout` elapses.
  private func waitUntil(timeout: TimeInterval = 5, _ condition: @Sendable () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline {
        return
      }
      try await Task.sleep(nanoseconds: 20_000_000) // 20ms
    }
  }

  /// Connects a client socket to `path`, returning the connected fd. Crashes on
  /// failure (a test setup error).
  private func connect(toSocketPath path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(fd >= 0, "socket() failed (errno \(errno))")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    precondition(path.utf8.count < capacity, "socket path too long for sun_path")
    withUnsafeMutablePointer(to: &addr.sun_path) { rawPointer in
      rawPointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
        _ = strncpy(destination, path, capacity - 1)
      }
    }
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    let result = withUnsafePointer(to: &addr) { addrPointer in
      addrPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        Darwin.connect(fd, sockaddrPointer, length)
      }
    }
    precondition(result == 0, "connect() failed (errno \(errno))")
    return fd
  }

  /// Connects a client socket to `host:port` over TCP, returning the connected fd.
  /// Crashes on failure (a test setup error).
  private func connect(toHost host: String, port: Int) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0, "socket() failed (errno \(errno))")
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    precondition(inet_pton(AF_INET, host, &addr.sin_addr) == 1, "inet_pton failed for \(host)")
    let length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafePointer(to: &addr) { addrPointer in
      addrPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        Darwin.connect(fd, sockaddrPointer, length)
      }
    }
    precondition(result == 0, "connect() failed (errno \(errno))")
    return fd
  }

  /// Reads from `fd` to EOF, returning the bytes with any trailing newline
  /// stripped (the server writes one response line then closes).
  private func readResponse(_ fd: Int32) -> Data {
    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 1024)
    while true {
      let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if n <= 0 {
        break
      }
      data.append(contentsOf: chunk[0..<n])
    }
    while data.last == 0x0A {
      data.removeLast()
    }
    return data
  }

  private func writeLine(_ line: String, to fd: Int32) {
    var bytes = Array(line.utf8)
    bytes.append(UInt8(ascii: "\n"))
    bytes.withUnsafeBytes { raw in
      _ = Darwin.write(fd, raw.baseAddress, raw.count)
    }
  }

  /// Best-effort: sends one JSON-RPC line to the server to count as activity,
  /// ignoring any failure (so a slow/closed socket can't crash the test).
  private func sendActivity(toSocketPath path: String) {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard path.utf8.count < capacity else { return }
    withUnsafeMutablePointer(to: &addr.sun_path) { rawPointer in
      rawPointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
        _ = strncpy(destination, path, capacity - 1)
      }
    }
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &addr) { addrPointer in
      addrPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
        Darwin.connect(fd, sockaddrPointer, length)
      }
    }
    guard connected == 0 else { return }
    writeLine(#"{"jsonrpc":"2.0","method":"ping"}"#, to: fd)
    // Keep the connection open and read until the server closes it (its receipt
    // ack), so the request is reliably delivered.
    var byte: UInt8 = 0
    while Darwin.read(fd, &byte, 1) > 0 {}
  }
}

/// Thread-safe collector for the requests the server hands to its handler (which
/// is invoked on a NIO event-loop thread).
private final class RequestRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [JSONRPCRequest] = []

  func record(_ request: JSONRPCRequest) {
    lock.lock()
    defer { lock.unlock() }
    storage.append(request)
  }

  var requests: [JSONRPCRequest] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return storage.count
  }
}

/// Exercises the `.metaIdentity` server path through the `CompanionTLS.provider`
/// seam. Serialized because it mutates the process-wide provider; the other suite
/// never reads it (its tests use `.disabled` / `.certificate`).
@Suite(.serialized)
struct CompanionServerMetaTLSTests {
  @Test
  func metaIdentityConsultsProviderAndFailsOnBadCert() async throws {
    // A provider pointing at a bogus PEM proves the `.metaIdentity` path is wired:
    // start() must consult it and fail loading the certificate.
    let bogus = (NSTemporaryDirectory() as NSString)
      .appendingPathComponent("bogus_\(UUID().uuidString).pem")
    CompanionTLS.provider = FakeCompanionTLSProvider(identity: CompanionTLSIdentity(combinedPEMPath: bogus))
    defer { CompanionTLS.provider = nil }

    try await withServer(tls: .metaIdentity) { server in
      do {
        _ = try await server.start()
        Issue.record("expected start() to fail loading the provider's certificate")
      } catch let error as CompanionServerError {
        guard case .tlsCertificateLoadFailed = error else {
          Issue.record("expected .tlsCertificateLoadFailed, got \(error)")
          return
        }
      }
    }
  }

  @Test
  func metaIdentityWithoutProviderBindsPlaintext() async throws {
    // With no provider registered, `.metaIdentity` degrades to a plaintext bind
    // rather than failing.
    CompanionTLS.provider = nil

    try await withServer(tls: .metaIdentity) { server in
      let info = try await server.start()
      guard case .tcp = info.address else {
        Issue.record("expected a .tcp address, got \(info.address)")
        return
      }
    }
  }

  /// Runs `body` with a TCP `CompanionServer` on an isolated registry, closing it
  /// afterward regardless of outcome.
  private func withServer(
    tls: CompanionServerTLS,
    _ body: (CompanionServer) async throws -> Void
  ) async throws {
    let directory = (NSTemporaryDirectory() as NSString)
      .appendingPathComponent("companion_meta_tls_tests_\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let registry = CompanionRegistry(
      stateFilePath: (directory as NSString).appendingPathComponent("state"))
    let server = CompanionServer(
      udid: "TEST-\(UUID().uuidString)", version: .v2,
      listen: .tcp(host: "127.0.0.1", port: 0, tls: tls),
      registry: registry)
    do {
      try await body(server)
    } catch {
      try? await server.close()
      throw error
    }
    try await server.close()
  }
}

/// A `CompanionTLSProvider` that returns a fixed identity, for exercising the seam.
private struct FakeCompanionTLSProvider: CompanionTLSProvider {
  let identity: CompanionTLSIdentity
  func clientIdentity() -> CompanionTLSIdentity? { identity }
  func serverIdentity() -> CompanionTLSIdentity? { identity }
}

@Suite
struct IdleShutdownMonitorTests {
  @Test
  func beginActivityBeforeStartHoldsOffShutdownUntilActivityEnds() async throws {
    let fired = OSAllocatedUnfairLock(initialState: false)
    let monitor = IdleShutdownMonitor(timeout: 0.05) {
      fired.withLock { $0 = true }
    }
    defer { monitor.stop() }

    // Activity begins before `start()` arms the timer.
    monitor.beginActivity()
    monitor.start()

    // Wait past the 50ms timeout while activity is still in flight; must not fire.
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(fired.withLock { $0 } == false)

    // Once activity ends, the full countdown runs and triggers shutdown.
    monitor.endActivity()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(fired.withLock { $0 } == true)
  }

  @Test
  func staleTimerGenerationDoesNotFireWhileActivityIsInFlight() {
    let fireCount = OSAllocatedUnfairLock(initialState: 0)
    let monitor = IdleShutdownMonitor(timeout: 60) {
      fireCount.withLock { $0 += 1 }
    }
    defer { monitor.stop() }

    monitor.start() // arms generation 1
    monitor.beginActivity() // invalidates to generation 2, inFlight == 1
    monitor.fire(generation: 1) // stale tick from generation 1
    monitor.fire(generation: 2) // even a matching generation must not fire with inFlight == 1
    #expect(fireCount.withLock { $0 } == 0)
  }
}
