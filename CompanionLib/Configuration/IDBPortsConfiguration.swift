/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
import GRPCNIOTransportCore
import NIOCore

/// A `--grpc-bind-address` the companion cannot listen on.
enum GRPCBindAddressError: Error {
  case notAnIPAddress(String)
  case unixDomainSocket(path: String)
  case ephemeralPortWithSeveralAddresses(count: Int)
}

extension GRPCBindAddressError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case let .notAnIPAddress(value):
      return "'\(value)' in --grpc-bind-address is not an IPv4 or IPv6 address"
    case let .unixDomainSocket(path):
      return "--grpc-bind-address applies to TCP and cannot be combined with --grpc-domain-sock \(path)"
    case let .ephemeralPortWithSeveralAddresses(count):
      return "--grpc-bind-address names \(count) addresses, which need a fixed --grpc-port to share instead of 0"
    }
  }
}

public enum GRPCConnectionTarget: CustomStringConvertible {
  enum ExtractionError: Error {
    case failedToExtractAssociatedInfo
  }

  case tcpPort(port: Int)
  case unixDomainSocket(String)

  /// The addresses the server listens on, one socket each. Without `bindAddress` a TCP server listens on the IPv6
  /// wildcard address, which accepts IPv4 connections too. `bindAddress` is a comma-separated list of IP addresses,
  /// each listened on at the same port.
  func listenAddresses(bindAddress: String?) throws -> [GRPCNIOTransportCore.SocketAddress] {
    switch self {
    case let .tcpPort(port):
      guard let bindAddress else {
        return [.ipv6(host: "::", port: port)]
      }
      let addresses = try bindAddress.split(separator: ",", omittingEmptySubsequences: false).map { entry in
        let host = entry.trimmingCharacters(in: .whitespaces)
        switch try? NIOCore.SocketAddress(ipAddress: host, port: port) {
        case .v4:
          return GRPCNIOTransportCore.SocketAddress.ipv4(host: host, port: port)
        case .v6:
          return GRPCNIOTransportCore.SocketAddress.ipv6(host: host, port: port)
        default:
          throw GRPCBindAddressError.notAnIPAddress(host)
        }
      }
      // Each address is bound on its own, so with port 0 each would get a different port.
      guard port != 0 || addresses.count == 1 else {
        throw GRPCBindAddressError.ephemeralPortWithSeveralAddresses(count: addresses.count)
      }
      return addresses

    case let .unixDomainSocket(path):
      guard bindAddress == nil else {
        throw GRPCBindAddressError.unixDomainSocket(path: path)
      }
      return [.unixDomainSocket(path: path)]
    }
  }

  func outputDescription(for socketAddress: GRPCNIOTransportCore.SocketAddress) throws -> [String: Any] {
    switch self {
    case .tcpPort:
      guard let port = socketAddress.ipv6?.port ?? socketAddress.ipv4?.port else {
        throw ExtractionError.failedToExtractAssociatedInfo
      }
      return [
        "grpc_swift_port": port,
        "grpc_port": port,
      ]

    case .unixDomainSocket:
      guard let path = socketAddress.unixDomainSocket?.path else {
        throw ExtractionError.failedToExtractAssociatedInfo
      }
      return ["grpc_path": path]
    }
  }

  /// The startup report for a server listening on `socketAddresses`. Given a `--grpc-bind-address`, it also carries
  /// `grpc_bind_addresses`, the IP address of every listening socket, so a launcher can confirm the binding: a companion
  /// that predates the option does not report it.
  func outputDescription(
    for socketAddresses: [GRPCNIOTransportCore.SocketAddress],
    bindAddressGiven: Bool
  ) throws -> [String: Any] {
    guard let first = socketAddresses.first else {
      throw ExtractionError.failedToExtractAssociatedInfo
    }
    var description = try outputDescription(for: first)
    if bindAddressGiven {
      description["grpc_bind_addresses"] = try socketAddresses.map { address in
        guard let host = address.ipv4?.host ?? address.ipv6?.host else {
          throw ExtractionError.failedToExtractAssociatedInfo
        }
        return host
      }
    }
    return description
  }

  public var description: String {
    switch self {
    case let .tcpPort(port):
      return "tcp port \(port)"
    case let .unixDomainSocket(path):
      return "unix socket \(path)"
    }
  }

  var supportsTLSCert: Bool {
    switch self {
    case .unixDomainSocket:
      return false
    case .tcpPort:
      return true
    }
  }
}

public struct IDBPortsConfiguration {

  private enum Key {
    static let debugPort = "-debug-port"
    static let grpcDomainSock = "-grpc-domain-sock"
    static let tlsCertPath = "-tls-cert-path"
    static let grpcPort = "-grpc-port"
    static let allowedForwardPorts = "-allowed-forward-ports"
    static let grpcBindAddress = "-grpc-bind-address"
  }

  private let grpcDomainSocket: String?

  private let grpcPort: Int

  public let debugserverPort: Int

  /// If nil, the TCP port listens unencrypted.
  let tlsCertPath: String?

  /// Forwarding is disabled unless an explicit device port policy is supplied.
  let allowedForwardPorts: String?

  /// Comma-separated IP addresses the TCP server listens on. If nil, it listens on the IPv6 wildcard address.
  let grpcBindAddress: String?

  public var swiftServerTarget: GRPCConnectionTarget {
    if let grpcDomainSocket, !grpcDomainSocket.isEmpty {
      return .unixDomainSocket(grpcDomainSocket)
    } else {
      return .tcpPort(port: grpcPort)
    }
  }

  public init(arguments: UserDefaults) {
    self.debugserverPort = arguments.string(forKey: Key.debugPort).flatMap(Int.init) ?? 10881
    self.grpcPort = arguments.string(forKey: Key.grpcPort).flatMap(Int.init) ?? 10882
    self.grpcDomainSocket = arguments.string(forKey: Key.grpcDomainSock)
    self.tlsCertPath = arguments.string(forKey: Key.tlsCertPath)
    self.allowedForwardPorts = arguments.string(forKey: Key.allowedForwardPorts)
    self.grpcBindAddress = arguments.string(forKey: Key.grpcBindAddress)
  }
}
