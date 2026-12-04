/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
@preconcurrency import FBControlCore
import FBXCTestCore
import Foundation
import GRPCCore
import NIOCore
import NIOPosix
import Testing

/// Connects to `ip`:`port` over TCP and returns the error, or nil if the connection was accepted.
private func connectionError(ip: String, port: Int) async throws -> (any Error)? {
  let address = try NIOCore.SocketAddress(ipAddress: ip, port: port)
  do {
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connectTimeout(.seconds(5))
      .connect(to: address)
      .get()
    try await channel.close()
    return nil
  } catch {
    return error
  }
}

private func expectAccepted(ip: String, port: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
  let error = try await connectionError(ip: ip, port: port)
  #expect(error == nil, "connecting to \(ip) port \(port) failed: \(String(describing: error))", sourceLocation: sourceLocation)
}

private func expectRefused(ip: String, port: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
  let error = try await connectionError(ip: ip, port: port)
  #expect(
    (error as? IOError)?.errnoCode == ECONNREFUSED,
    "connecting to \(ip) port \(port) gave \(String(describing: error)), not a refused connection",
    sourceLocation: sourceLocation)
}

/// A TCP port nothing listens on, for tests that bind several addresses and so need a fixed port.
private func unusedPort() async throws -> Int {
  let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
    .bind(host: "::", port: 0)
    .get()
  let port = channel.localAddress?.port
  try await channel.close()
  return try #require(port)
}

/// An address of this host that is neither loopback nor link-local, if it has one.
private let nonLoopbackAddress: String? = {
  guard let devices = try? System.enumerateDevices() else { return nil }
  for device in devices {
    guard let address = device.address, let ip = address.ipAddress else { continue }
    switch address {
    case .v4 where !ip.hasPrefix("127."):
      return ip
    case .v6 where ip != "::1" && !ip.lowercased().hasPrefix("fe80:"):
      return ip
    default:
      continue
    }
  }
  return nil
}()

@Suite("Companion server bind address", .serialized)
struct CompanionServerBindAddressTests {
  @MainActor
  private func withServer(arguments: [String: String], _ body: (CompanionServerReport) async throws -> Void) async throws {
    let logger = IDBLogger(loggers: [])
    try await withCompanionServer(
      "bind-target",
      makingTargetSets: [{ @MainActor in TargetSetDouble(targets: ["bind-target": MacDevice(logger: logger)]) }],
      logger: logger,
      arguments: arguments,
      body)
  }

  @Test("Without a bind address the server accepts IPv4 and IPv6 loopback connections") @MainActor
  func defaultListenerAcceptsBothLoopbackFamilies() async throws {
    try await withServer(arguments: [:]) { report in
      #expect(report.bindAddresses == nil)
      try await expectAccepted(ip: "::1", port: report.port)
      try await expectAccepted(ip: "127.0.0.1", port: report.port)
    }
  }

  @Test(
    "Without a bind address the server accepts connections on a non-loopback address",
    .enabled(if: nonLoopbackAddress != nil, "This host has no address other than loopback and link-local")) @MainActor
  func defaultListenerAcceptsNonLoopbackAddress() async throws {
    let ip = try #require(nonLoopbackAddress)
    try await withServer(arguments: [:]) { report in
      try await expectAccepted(ip: ip, port: report.port)
    }
  }

  @Test("Binding both loopback addresses accepts IPv4 and IPv6 loopback connections") @MainActor
  func loopbackBindAcceptsBothLoopbackFamilies() async throws {
    let port = try await unusedPort()
    try await withServer(arguments: ["-grpc-port": String(port), "-grpc-bind-address": "127.0.0.1,::1"]) {
      #expect($0.port == port)
      #expect($0.bindAddresses == ["127.0.0.1", "::1"])
      try await expectAccepted(ip: "::1", port: port)
      try await expectAccepted(ip: "127.0.0.1", port: port)
    }
  }

  @Test(
    "Binding both loopback addresses refuses connections on a non-loopback address",
    .enabled(if: nonLoopbackAddress != nil, "This host has no address other than loopback and link-local")) @MainActor
  func loopbackBindRefusesNonLoopbackAddress() async throws {
    let ip = try #require(nonLoopbackAddress)
    let port = try await unusedPort()
    try await withServer(arguments: ["-grpc-port": String(port), "-grpc-bind-address": "127.0.0.1,::1"]) { report in
      try await expectRefused(ip: ip, port: report.port)
    }
  }

  // An IPv6 socket bound to ::1 does not accept IPv4 connections, even with IPV6_V6ONLY off: only the wildcard
  // address accepts IPv4-mapped connections. Covering both loopback families takes a listener for each.
  @Test("Binding ::1 alone refuses IPv4 loopback connections") @MainActor
  func ipv6LoopbackBindRefusesIPv4Loopback() async throws {
    try await withServer(arguments: ["-grpc-bind-address": "::1"]) { report in
      #expect(report.bindAddresses == ["::1"])
      try await expectAccepted(ip: "::1", port: report.port)
      try await expectRefused(ip: "127.0.0.1", port: report.port)
    }
  }

  @Test("Binding 127.0.0.1 alone refuses IPv6 loopback connections") @MainActor
  func ipv4LoopbackBindRefusesIPv6Loopback() async throws {
    try await withServer(arguments: ["-grpc-bind-address": "127.0.0.1"]) { report in
      #expect(report.bindAddresses == ["127.0.0.1"])
      try await expectAccepted(ip: "127.0.0.1", port: report.port)
      try await expectRefused(ip: "::1", port: report.port)
    }
  }

  @Test("A listener that cannot bind stops the server and closes the other listeners") @MainActor
  func unbindableAddressFailsStartupAndClosesOtherListeners() async throws {
    let port = try await unusedPort()
    // 192.0.2.1 is reserved for documentation (RFC 5737), so no host has it and binding it fails.
    let error = await #expect(throws: (any Error).self) {
      try await withServer(arguments: ["-grpc-port": String(port), "-grpc-bind-address": "127.0.0.1,192.0.2.1"]) { _ in }
    }
    #expect((error as? RuntimeError)?.code != .serverIsStopped, "startup reported \(String(describing: error))")
    try await expectRefused(ip: "127.0.0.1", port: port)
  }

  // The listeners stand in for `GRPCServer.serve()`, which ends once the task running it is cancelled.
  @Test("A listener that fails while another serves stops it, and its own error is thrown", .timeLimit(.minutes(1)))
  func failingListenerStopsTheOthersAndItsErrorIsThrown() async throws {
    struct ListenerFailure: Error {}
    let siblingServing = AsyncEvent<Void>()
    let siblingStopped = AsyncEvent<Bool>()
    await #expect(throws: ListenerFailure.self) {
      try await GRPCSwiftServer.serveListeners([
        {
          siblingServing.happen()
          do {
            try await Task.sleep(for: .seconds(3600))
          } catch {
            siblingStopped.happen(Task.isCancelled)
            throw error
          }
        },
        {
          try await siblingServing.wait(timeout: 10, waitingFor: "the other listener to serve")
          throw ListenerFailure()
        },
      ])
    }
    let siblingWasCancelled = try await siblingStopped.wait(timeout: 10, waitingFor: "the serving listener to stop")
    #expect(siblingWasCancelled)
  }

  @Test("A bind address that is not an IP address stops the server from starting") @MainActor
  func hostNameBindAddressFailsStartup() async throws {
    let error = await #expect(throws: GRPCBindAddressError.self) {
      try await withServer(arguments: ["-grpc-bind-address": "localhost"]) { _ in }
    }
    guard case .notAnIPAddress("localhost")? = error else {
      Issue.record("Expected notAnIPAddress(\"localhost\"), got \(String(describing: error))")
      return
    }
  }
}
