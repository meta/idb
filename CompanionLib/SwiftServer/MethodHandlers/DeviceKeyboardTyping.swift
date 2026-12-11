/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBDeviceHID
import FBKeyboardCore
import Foundation
import GRPCCore
import IDBConcurrency

/// Layout data is host-side; selecting the phone's input mode remains the caller's responsibility.
enum DeviceKeyboardTyping {
  static func sequence(
    for text: String, layout: String?, version: String,
    loadMap: @Sendable (String, String) async throws -> KeyboardLayoutMap = { try await map(layout: $0, version: $1) }
  ) async throws -> DeviceHIDKeySequence {
    guard let layout, !layout.isEmpty else {
      throw RPCError(code: .invalidArgument, message: "Physical text requires an explicit --layout; the device's active layout cannot be read")
    }
    let isUS = layout.caseInsensitiveCompare("US") == .orderedSame
    let normalized = text.precomposedStringWithCanonicalMapping
    if isUS, normalized.allSatisfy({ KeyboardUSLayoutMap.stroke(for: $0) != nil }) {
      return try .text(normalized, layout: "US")
    }
    try Task.checkCancellation()
    let map = try await loadMap(isUS ? "US" : layout, version)
    try Task.checkCancellation()
    return try .text(normalized, layout: layout, map: map)
  }

  struct Runtime: Sendable {
    let identifier: String
    let version: String
    let buildversion: String
    let runtimeRoot: String
    let isAvailable: Bool
  }

  private struct RuntimeRow: Decodable {
    let identifier: String?
    let version: String?
    let buildversion: String?
    let runtimeRoot: String?
    let isAvailable: Bool?

    private enum CodingKeys: String, CodingKey {
      case identifier, version, buildversion, runtimeRoot, isAvailable
    }

    init(from decoder: any Decoder) throws {
      let container = try? decoder.container(keyedBy: CodingKeys.self)
      identifier = try? container?.decode(String.self, forKey: .identifier)
      version = try? container?.decode(String.self, forKey: .version)
      buildversion = try? container?.decode(String.self, forKey: .buildversion)
      runtimeRoot = try? container?.decode(String.self, forKey: .runtimeRoot)
      isAvailable = try? container?.decode(Bool.self, forKey: .isAvailable)
    }
  }

  private struct Inventory: Decodable {
    let runtimes: [RuntimeRow]
  }

  /// Patch-level runtime differences remain diagnostic metadata, not a claim of device equivalence.
  static func selectRuntime(from data: Data, version: String) throws -> Runtime {
    guard data.count <= 1_048_576 else {
      throw RPCError(code: .failedPrecondition, message: "Simulator runtime inventory exceeds one MiB")
    }
    let versionParts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard (2...3).contains(versionParts.count), versionParts.allSatisfy({ Int($0).map { $0 >= 0 } ?? false }),
      let major = Int(versionParts[0]), let minor = Int(versionParts[1]), major > 0, minor >= 0
    else {
      throw RPCError(code: .failedPrecondition, message: "Cannot determine the physical device's iOS version for keyboard layout data")
    }
    let runtimes: [RuntimeRow]
    do {
      runtimes = try JSONDecoder().decode(Inventory.self, from: data).runtimes
    } catch {
      throw RPCError(code: .failedPrecondition, message: "Simulator runtime inventory is malformed: \(error)")
    }
    guard runtimes.count <= 512 else {
      throw RPCError(code: .failedPrecondition, message: "Simulator runtime inventory exceeds its entry bound")
    }
    var matches: [RuntimeRow] = []
    for runtime in runtimes {
      guard runtime.isAvailable == true, runtime.identifier?.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") == true else { continue }
      guard let runtimeVersion = runtime.version else {
        throw RPCError(code: .failedPrecondition, message: "An available iOS simulator runtime has no version metadata")
      }
      let parts = runtimeVersion.split(separator: ".", omittingEmptySubsequences: false)
      guard (2...3).contains(parts.count), parts.allSatisfy({ Int($0).map { $0 >= 0 } ?? false }) else {
        throw RPCError(code: .failedPrecondition, message: "An available iOS simulator runtime has malformed version metadata")
      }
      if Int(parts[0]) == major && Int(parts[1]) == minor { matches.append(runtime) }
    }
    let exact = matches.filter { $0.version == version }
    let selected = exact.isEmpty ? matches : exact
    guard selected.count == 1, let runtime = selected.first else {
      throw RPCError(code: .failedPrecondition, message: "Physical text needs exactly one available iOS \(major).\(minor) simulator runtime for layout data; found \(selected.count)")
    }
    guard let identifier = runtime.identifier, let runtimeVersion = runtime.version,
      let root = runtime.runtimeRoot, root.hasPrefix("/"), root.hasSuffix(".simruntime/Contents/Resources/RuntimeRoot"),
      let build = runtime.buildversion, !build.isEmpty
    else {
      throw RPCError(code: .failedPrecondition, message: "The selected iOS simulator runtime has incomplete or invalid layout metadata")
    }
    return Runtime(identifier: identifier, version: runtimeVersion, buildversion: build, runtimeRoot: root, isAvailable: true)
  }

  private static func map(layout: String, version: String) async throws -> KeyboardLayoutMap {
    let output = AccumulatingBuffer(capacity: 1_048_577)
    let error = AccumulatingBuffer(capacity: Subprocess.errorMessageLength)
    let command = Subprocess(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "runtimes", "--json"])
    let status = try await command.withRunning(output: .consumer(output), error: .consumer(error), gracePeriod: 1) { running in
      try await running.terminationStatus(within: 10)
    }
    guard status == .exited(0) else {
      throw RPCError(code: .failedPrecondition, message: "Could not read simulator keyboard layout runtime inventory: \(String(decoding: error.data(), as: UTF8.self))")
    }
    let runtime = try selectRuntime(from: output.data(), version: version)
    let result = try await Task<KeyboardLayoutMap, any Error>.timeout(nanoseconds: 10_000_000_000) {
      try await load(layout: layout, runtimeRoot: runtime.runtimeRoot)
    }
    try Task.checkCancellation()
    ControlCoreGlobalConfiguration.defaultLogger.log("Physical text uses \(layout) layout data from iOS \(runtime.version) simulator build \(runtime.buildversion); the phone must already use that layout")
    return result
  }

  /// The plist is the allowlist of filenames; no caller-supplied layout name is used as a path.
  static func layoutData(
    named layout: String, inventory: Data,
    read: (String) throws -> Data
  ) throws -> Data {
    let plist = unsafe try PropertyListSerialization.propertyList(from: inventory, format: nil)
    guard let layouts = plist as? [String: [String: Any]], layouts.count <= 4096,
      let filename = layouts[layout]?["KeyLayoutFileName"] as? String,
      filename == (filename as NSString).lastPathComponent, filename.hasSuffix(".uchr"),
      !filename.contains("\\"), !filename.contains("\0"), filename.count <= 255
    else {
      throw RPCError(code: .invalidArgument, message: "The simulator runtime has no usable hardware keyboard layout named \(layout)")
    }
    return try read(filename)
  }

  static func load(
    layout: String, runtimeRoot: String,
    readData: @escaping @Sendable (String) throws -> Data = { try boundedData(at: $0) }
  ) async throws -> KeyboardLayoutMap {
    struct State {
      var result: Result<KeyboardLayoutMap, any Error>?
      var continuation: CheckedContinuation<KeyboardLayoutMap, any Error>?
    }
    let state = Atomic(wrappedValue: State())
    @Sendable func finish(_ result: Result<KeyboardLayoutMap, any Error>) {
      let continuation = state.sync { state -> CheckedContinuation<KeyboardLayoutMap, any Error>? in
        guard state.result == nil else { return nil }
        state.result = result
        let continuation = state.continuation
        state.continuation = nil
        return continuation
      }
      continuation?.resume(with: result)
    }
    @Sendable func checkActive() throws {
      guard state.sync(execute: { $0.result == nil }) else { throw CancellationError() }
    }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let completed = state.sync { state -> Result<KeyboardLayoutMap, any Error>? in
          if let result = state.result { return result }
          state.continuation = continuation
          return nil
        }
        if let completed {
          continuation.resume(with: completed)
          return
        }
        Thread.detachNewThread {
          do {
            try checkActive()
            let bundle = ((runtimeRoot as NSString).appendingPathComponent("System/Library/KeyboardLayouts") as NSString)
              .appendingPathComponent("USBKeyboardLayouts.bundle")
            let inventoryPath = (bundle as NSString).appendingPathComponent("USBKeyboardLayouts.plist")
            let inventory = try readData(inventoryPath)
            try checkActive()
            var dataPath = inventoryPath
            let data: Data
            do {
              data = try layoutData(named: layout, inventory: inventory) { filename in
                try checkActive()
                dataPath = ((bundle as NSString).appendingPathComponent("uchrs") as NSString).appendingPathComponent(filename)
                return try readData(dataPath)
              }
            } catch let error as CancellationError {
              throw error
            } catch let error as RPCError {
              throw RPCError(code: error.code, message: "Could not load hardware keyboard layout data at \(dataPath): \(error.message)", cause: error)
            } catch {
              throw RPCError(code: .failedPrecondition, message: "Could not load hardware keyboard layout data at \(dataPath): \(error.localizedDescription)", cause: error)
            }
            try checkActive()
            guard let map = KeyboardLayoutMap(uchr: data) else {
              throw RPCError(code: .failedPrecondition, message: "The hardware keyboard layout data at \(dataPath) has invalid table storage")
            }
            finish(.success(map))
          } catch { finish(.failure(error)) }
        }
      }
    } onCancel: {
      finish(.failure(CancellationError()))
    }
  }

  private static func boundedData(at path: String) throws -> Data {
    let data: Data
    do {
      let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
      do {
        data = try handle.read(upToCount: 1_048_577) ?? Data()
        try handle.close()
      } catch {
        try? handle.close()
        throw error
      }
    } catch {
      throw RPCError(code: .failedPrecondition, message: "Could not read hardware keyboard layout data at \(path): \(error.localizedDescription)", cause: error)
    }
    guard data.count <= 1_048_576 else {
      throw RPCError(code: .failedPrecondition, message: "Hardware keyboard layout data at \(path) exceeds one MiB")
    }
    return data
  }
}
