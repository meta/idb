/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import FBDeviceHID
import Foundation
import GRPCCore
import IDBConcurrency
import IDBGRPCSwift
import SwiftProtobuf
import Testing

@Suite("Physical text layout sources")
struct DeviceKeyboardTypingTests {
  private static func runtime(_ version: String, name: String = "iOS", available: Bool = true, root: String? = nil) -> [String: Any] {
    [
      "identifier": "com.apple.CoreSimulator.SimRuntime.\(name)-27-2", "version": version,
      "buildversion": "24B-test", "isAvailable": available,
      "runtimeRoot": root ?? "/test/iOS.simruntime/Contents/Resources/RuntimeRoot",
    ]
  }

  private static func inventory(_ rows: [[String: Any]]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["runtimes": rows])
  }

  @Test func matchingRuntimeUsesExactPatchOrOneMajorMinorMatch() throws {
    let data = try Self.inventory([Self.runtime("27.1"), Self.runtime("27.2"), Self.runtime("27.2.1")])
    #expect(try DeviceKeyboardTyping.selectRuntime(from: data, version: "27.2.1").version == "27.2.1")
    #expect(try DeviceKeyboardTyping.selectRuntime(from: Self.inventory([Self.runtime("27.2")]), version: "27.2.1").version == "27.2")
  }

  @Test func irrelevantIncompleteRowsDoNotAbortMatchingRuntime() throws {
    let unavailable: [String: Any] = ["identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "isAvailable": false]
    let otherPlatform: [String: Any] = ["identifier": "com.apple.CoreSimulator.SimRuntime.tvOS-27-2", "version": "27.2", "isAvailable": true, "runtimeRoot": 4]
    let data = try JSONSerialization.data(withJSONObject: ["runtimes": [Self.runtime("27.2"), unavailable, otherPlatform, NSNull(), "not a runtime"]])
    #expect(try DeviceKeyboardTyping.selectRuntime(from: data, version: "27.2.1").version == "27.2")
  }

  @Test(arguments: ["runtimeRoot", "buildversion"])
  func incompleteMatchingRowsCannotBeDroppedToResolveAmbiguity(_ field: String) throws {
    var incomplete = Self.runtime("27.2")
    incomplete.removeValue(forKey: field)
    for rows in [[incomplete], [incomplete, Self.runtime("27.2")]] {
      #expect(throws: RPCError.self) { try DeviceKeyboardTyping.selectRuntime(from: Self.inventory(rows), version: "27.2.1") }
    }
  }

  @Test(arguments: ["not JSON", "[]", "{}", #"{"runtimes":{}}"#])
  func malformedInventoriesProduceTypedPreparationErrors(_ json: String) throws {
    do {
      _ = try DeviceKeyboardTyping.selectRuntime(from: Data(json.utf8), version: "27.2.1")
      Issue.record("Malformed runtime inventory was accepted")
    } catch let error as RPCError {
      #expect(error.code == .failedPrecondition)
      #expect(error.message.hasPrefix("Simulator runtime inventory is malformed:"))
    }
  }

  @Test func anAvailableIOSRuntimeWithUnknownVersionRejectsWithoutGuessing() throws {
    var incomplete = Self.runtime("27.2")
    incomplete.removeValue(forKey: "version")
    #expect(throws: RPCError.self) { try DeviceKeyboardTyping.selectRuntime(from: Self.inventory([incomplete, Self.runtime("27.2")]), version: "27.2.1") }
  }

  @Test func ambiguousUnavailableAndDifferentPlatformRuntimesReject() throws {
    for rows in [
      [Self.runtime("27.2"), Self.runtime("27.2", root: "/other/iOS.simruntime/Contents/Resources/RuntimeRoot")],
      [Self.runtime("27.2", available: false)], [Self.runtime("27.2", name: "tvOS")],
      [Self.runtime("27.1")], [Self.runtime("27.2", root: "relative")],
    ] {
      #expect(throws: RPCError.self) { try DeviceKeyboardTyping.selectRuntime(from: Self.inventory(rows), version: "27.2.1") }
    }
  }

  @Test(arguments: ["", "unknown", "27", "27.two", "-1.2", "27.-1"])
  func unknownDeviceVersionRejects(_ version: String) throws {
    #expect(throws: RPCError.self) { try DeviceKeyboardTyping.selectRuntime(from: Self.inventory([Self.runtime("27.2")]), version: version) }
  }

  @Test func inventoryAndEntryBoundsReject() throws {
    #expect(throws: RPCError.self) { try DeviceKeyboardTyping.selectRuntime(from: Data(repeating: 0x20, count: 1_048_577), version: "27.2") }
    #expect(throws: RPCError.self) {
      try DeviceKeyboardTyping.selectRuntime(from: Self.inventory(Array(repeating: Self.runtime("27.2"), count: 513)), version: "27.2")
    }
  }

  private static func layouts(_ filename: String) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: ["French": ["KeyLayoutFileName": filename]], format: .binary, options: 0)
  }

  @Test func layoutNameSelectsOnlyTheDeclaredFilename() throws {
    var read: [String] = []
    let expected = Data([1, 2, 3])
    let actual = try DeviceKeyboardTyping.layoutData(named: "French", inventory: Self.layouts("French.uchr")) { filename in
      read.append(filename)
      return expected
    }
    #expect(actual == expected)
    #expect(read == ["French.uchr"])
    #expect(throws: RPCError.self) {
      try DeviceKeyboardTyping.layoutData(named: "../French", inventory: Self.layouts("French.uchr")) { _ in
        Issue.record("Unknown layout reached file reads")
        return expected
      }
    }
  }

  @Test(arguments: ["../French.uchr", "/French.uchr", "French\\.uchr", "French\0.uchr", "French.plist"])
  func unsafeOrUnexpectedFilenamesNeverReachReads(_ filename: String) throws {
    #expect(throws: RPCError.self) {
      try DeviceKeyboardTyping.layoutData(named: "French", inventory: Self.layouts(filename)) { _ in
        Issue.record("Unsafe layout filename was read")
        return Data()
      }
    }
  }

  @Test(arguments: ["invalid-table", "oversized-layout", "oversized-inventory", "missing-layout", "malformed-inventory"])
  func layoutFailuresIdentifyTheFileInvolved(_ failure: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = root.appendingPathComponent("System/Library/KeyboardLayouts/USBKeyboardLayouts.bundle")
    let uchrs = bundle.appendingPathComponent("uchrs")
    try FileManager.default.createDirectory(at: uchrs, withIntermediateDirectories: true)
    let inventoryPath = bundle.appendingPathComponent("USBKeyboardLayouts.plist")
    let layoutPath = uchrs.appendingPathComponent("French.uchr")
    let inventory =
      failure == "oversized-inventory"
      ? Data(repeating: 0, count: 1_048_577)
      : failure == "malformed-inventory" ? Data("not a plist".utf8) : try Self.layouts("French.uchr")
    try inventory.write(to: inventoryPath)
    if failure != "missing-layout" {
      let data = failure == "oversized-layout" ? Data(repeating: 0, count: 1_048_577) : Data([0])
      try data.write(to: layoutPath)
    }
    do {
      _ = try await DeviceKeyboardTyping.load(layout: "French", runtimeRoot: root.path)
      Issue.record("Invalid keyboard layout data was accepted")
    } catch let error as RPCError {
      let expectedPath = failure.hasSuffix("inventory") ? inventoryPath.path : layoutPath.path
      #expect(error.code == .failedPrecondition)
      #expect(error.message.contains(expectedPath))
      if failure.hasPrefix("oversized") { #expect(error.message.contains("exceeds one MiB")) }
      if failure == "invalid-table" { #expect(error.message.contains("invalid table storage")) }
      if failure == "missing-layout" { #expect(error.cause != nil) }
    }
  }

  @Test func ASCIIUSAndEmptyTextDoNotNeedRuntimeDiscovery() async throws {
    _ = try await DeviceKeyboardTyping.sequence(for: "aA!\n\t", layout: "US", version: "unknown") { _, _ in
      Issue.record("US ASCII reached runtime discovery")
      throw RPCError(code: .failedPrecondition, message: "unexpected runtime")
    }
    _ = try await DeviceKeyboardTyping.sequence(for: "", layout: "US", version: "unknown") { _, _ in
      Issue.record("Empty US text reached runtime discovery")
      throw RPCError(code: .failedPrecondition, message: "unexpected runtime")
    }
  }

  @Test func nonUSAndExtendedUSReachTheSelectedLayoutSource() async {
    for (text, layout) in [("é", "US"), ("é", "us"), ("é", "Us"), ("azerty", "French")] {
      let selected = Atomic(wrappedValue: [String]())
      await #expect(throws: RPCError.self) {
        _ = try await DeviceKeyboardTyping.sequence(for: text, layout: layout, version: "27.2.1") { name, version in
          selected.sync { $0 = [name, version] }
          throw RPCError(code: .failedPrecondition, message: "test unavailable data")
        }
      }
      #expect(selected.wrappedValue == [layout.caseInsensitiveCompare("US") == .orderedSame ? "US" : layout, "27.2.1"])
    }
  }

  @Test func missingLayoutRejectsBeforeDiscovery() async {
    await #expect(throws: RPCError.self) {
      _ = try await DeviceKeyboardTyping.sequence(for: "a", layout: nil, version: "27.2") { _, _ in
        Issue.record("Missing layout reached discovery")
        throw RPCError(code: .failedPrecondition, message: "unexpected runtime")
      }
    }
  }

  @Test func streamFailureNeverInvokesLayoutResolution() async {
    struct StreamFailure: Error {}
    let resolved = Atomic(wrappedValue: false)
    let stream = AsyncThrowingStream<Idb_HIDEvent, any Error> { continuation in
      continuation.yield(
        .with {
          $0.text = .with {
            $0.text = "bonjour"
            $0.layout = "French"
          }
        })
      continuation.finish(throwing: StreamFailure())
    }
    await #expect(throws: StreamFailure.self) {
      _ = try await DeviceHIDRequest.read(from: stream) { _, _ in
        resolved.sync { $0 = true }
        return try .text("a", layout: "US")
      }
    }
    #expect(!resolved.wrappedValue)
  }

  @Test func soleTextResolvesOnceAfterSuccessfulEOF() async throws {
    let resolved = Atomic(wrappedValue: [String]())
    let stream = AsyncStream<Idb_HIDEvent> { continuation in
      continuation.yield(
        .with {
          $0.text = .with {
            $0.text = "bonjour"
            $0.layout = "French"
          }
        })
      continuation.finish()
    }
    let request = try await DeviceHIDRequest.read(from: stream) { text, layout in
      resolved.sync { $0 = [text, layout ?? ""] }
      return try .text("a", layout: "US")
    }
    guard case .keys = request else {
      Issue.record("Text did not resolve to keyboard recipe")
      return
    }
    #expect(resolved.wrappedValue == ["bonjour", "French"])
  }
}
