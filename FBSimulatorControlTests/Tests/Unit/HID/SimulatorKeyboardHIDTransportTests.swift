/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreGraphics
import FBControlCore
@testable import FBSimulatorControl
import Foundation
import Testing
import XPC
import os

/// The hardware keyboard Full Keyboard Access takes its commands from, against a synthetic universal
/// HID service.
@Suite
struct SimulatorKeyboardHIDTransportTests {

  // MARK: - Wire encoding

  @Test
  func createServiceDeclaresAHardwareKeyboard() throws {
    let message = try encode(.createService(.hardwareKeyboard(serviceID: 0x201)))

    // The universal HID service takes no feature-service envelope.
    #expect(xpc_dictionary_get_count(message) == 2)
    #expect(xpc_get_type(xpc_dictionary_get_value(message, "isBarrier")!) == XPC_TYPE_BOOL)
    #expect(!xpc_dictionary_get_bool(message, "isBarrier"))

    let arguments = try #require(dictionary(message, "payload", "createService"))
    let properties = try #require(dictionary(arguments, "_0", "_CoreDevice_codablePropertyStorage"))
    #expect(typed(properties, "_ServiceID", "uint").map(xpc_uint64_get_value) == 0x201)
    #expect(typed(properties, "PrimaryUsagePage", "int").map(xpc_int64_get_value) == 1)
    #expect(typed(properties, "PrimaryUsage", "int").map(xpc_int64_get_value) == 6)
    #expect(string(typed(properties, "DeviceTypeHint", "string")) == "Keyboard")

    let pairs = try #require(typed(properties, "DeviceUsagePairs", "array"))
    #expect(xpc_array_get_count(pairs) == 1)
    let pair = try #require(xpc_dictionary_get_dictionary(xpc_array_get_value(pairs, 0), "dictionary"))
    #expect(typed(pair, "DeviceUsagePage", "int").map(xpc_int64_get_value) == 1)
    #expect(typed(pair, "DeviceUsage", "int").map(xpc_int64_get_value) == 6)
  }

  @Test
  func sendCarriesTheReportAndServiceID() throws {
    var report = UniversalHIDKeyboardReport()
    report.set(0x2B, pressed: true)
    let message = try encode(.send(report: report.data, serviceID: 0x201))

    let arguments = try #require(dictionary(message, "payload", "send"))
    #expect(data(xpc_dictionary_get_value(arguments, "_0")) == report.data)
    let serviceID = try #require(xpc_dictionary_get_value(arguments, "_1"))
    #expect(xpc_get_type(serviceID) == XPC_TYPE_UINT64)
    #expect(xpc_uint64_get_value(serviceID) == 0x201)
  }

  // MARK: - Keyboard report

  @Test
  func reportIsTheKeyboardBitmap() {
    var report = UniversalHIDKeyboardReport()
    #expect(report.bytes.count == 31)
    #expect(report.bytes[0] == 1)
    #expect(report.bytes.dropFirst() == Array(repeating: 0, count: 30)[...])

    // Tab (0x2B) is bit 8 + 43 = 51: byte 6, bit 3.
    report.set(0x2B, pressed: true)
    #expect(report.bytes[6] == 0x08)
    // Left Shift (0xE1) is bit 233: byte 29, bit 1.
    report.set(0xE1, pressed: true)
    #expect(report.bytes[29] == 0x02)
    #expect(report.bytes[6] == 0x08)

    report.set(0x2B, pressed: false)
    report.set(0xE1, pressed: false)
    #expect(report == UniversalHIDKeyboardReport())
  }

  @Test
  func reportFromKeys() {
    var expected = UniversalHIDKeyboardReport()
    expected.set(0x2B, pressed: true)
    expected.set(0xE1, pressed: true)
    #expect(UniversalHIDKeyboardReport(keys: [0xE1, 0x2B]) == expected)
  }

  @Test
  func reportIgnoresUsagesItDoesNotCarry() {
    var report = UniversalHIDKeyboardReport()
    for usage: UInt32 in [0, 1, 3, 0xE8, 0xFF, 0x1_0000] {
      #expect(!UniversalHIDKeyboardReport.carries(usage))
      report.set(usage, pressed: true)
    }
    #expect(report == UniversalHIDKeyboardReport())
    #expect(UniversalHIDKeyboardReport.carries(0x04))
    #expect(UniversalHIDKeyboardReport.carries(0xE7))
  }

  // MARK: - Transport

  @Test
  func firstSendAttachesTheKeyboardThenSendsReports() async throws {
    let peer = Self.universalHID()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    try await transport.send(keys: [0x2B], sequence: 0)
    try await transport.send(keys: [], sequence: 1)

    let messages = await peer.received(atLeast: 3)
    #expect(messages.map(Self.request) == ["createService", "send", "send"])
    #expect(Self.report(messages[1]) == UniversalHIDKeyboardReport(keys: [0x2B]).data)
    #expect(Self.report(messages[2]) == UniversalHIDKeyboardReport().data)
  }

  @Test
  func keyboardIsAttachedAgainAfterDTUHIDDropsTheConnection() async throws {
    let peer = Self.universalHID()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    try await transport.send(keys: [0x2B], sequence: 0)
    transport.observe(.interrupted)
    try await transport.send(keys: [], sequence: 1)

    let messages = await peer.received(atLeast: 4)
    #expect(messages.map(Self.request) == ["createService", "send", "createService", "send"])
  }

  @Test
  func unexpectedServiceIDIsAnError() async {
    let peer = Self.universalHID(serviceID: 0x205)
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    do {
      try await transport.send(keys: [0x2B], sequence: 0)
      Issue.record("Expected the attach to fail")
    } catch SimulatorHIDError.dtuhidKeyboardNotAttached {
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    let messages = await peer.received(atLeast: 1)
    #expect(messages.map(Self.request) == ["createService"])
  }

  @Test
  func concurrentSendsAttachTheKeyboardOnce() async throws {
    let peer = Self.universalHID()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    async let first: Void = transport.send(keys: [0x2B], sequence: 0)
    async let second: Void = transport.send(keys: [0x2B, 0x0B], sequence: 1)
    _ = try await (first, second)

    // The two can resume from the shared attach in either order; the later state is always the last written.
    let messages = await peer.received(atLeast: 2)
    let requests: [String?] = messages.map(Self.request)
    let attaches: Int = requests.filter { $0 == "createService" }.count
    #expect(attaches == 1)
    #expect(messages.last.flatMap(Self.report) == UniversalHIDKeyboardReport(keys: [0x2B, 0x0B]).data)
  }

  @Test
  func aReportOlderThanOneAlreadyWrittenIsDropped() async throws {
    let peer = Self.universalHID()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    try await transport.send(keys: [], sequence: 3)
    try await transport.send(keys: [0x2B], sequence: 2)
    try await transport.send(keys: [0x2B], sequence: 4)

    let messages = await peer.received(atLeast: 3)
    #expect(messages.map(Self.request) == ["createService", "send", "send"])
    #expect(Self.report(messages[1]) == UniversalHIDKeyboardReport().data)
    #expect(Self.report(messages[2]) == UniversalHIDKeyboardReport(keys: [0x2B]).data)
  }

  @Test
  func aFailedAttachIsTriedAgainOnTheNextSend() async throws {
    let replies = OSAllocatedUnfairLock(initialState: [UInt64(0x205), SimulatorKeyboardHIDTransport.serviceID])
    let peer = SyntheticXPCServices().register(SimulatorKeyboardHIDTransport.serviceName) { request in
      guard Self.request(request.message) == "createService" else { return }
      let reply = xpc_dictionary_create(nil, nil, 0)
      xpc_dictionary_set_uint64(reply, "serviceID", replies.withLock { $0.removeFirst() })
      request.reply(reply)
    }
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper())
    defer { transport.disconnect() }

    await #expect(throws: SimulatorHIDError.self) { try await transport.send(keys: [0x2B], sequence: 0) }
    try await transport.send(keys: [0x2B], sequence: 1)

    let messages = await peer.received(atLeast: 3)
    #expect(messages.map(Self.request) == ["createService", "createService", "send"])
  }

  @Test
  func aSendDuringAFlushIsDrainedByTheNextFlush() async throws {
    let peer = Self.universalHID()
    let sleeper = KeyboardDrainSleeper()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: sleeper)
    defer { transport.disconnect() }

    try await transport.send(keys: [0x2B], sequence: 0)
    sleeper.duringSleep.withLock { $0 = { try await transport.send(keys: [], sequence: 1) } }
    try await transport.flush()
    try await transport.flush()
    try await transport.flush()

    #expect(sleeper.sleeps.withLock { $0.count } == 2)
  }

  @Test
  func flushDrainsOnlyAfterSends() async throws {
    let sleeps = OSAllocatedUnfairLock(initialState: [Duration]())
    let peer = Self.universalHID()
    let transport = SimulatorKeyboardHIDTransport(channel: peer.channel(), sleeper: KeyboardDrainSleeper(sleeps: sleeps))
    defer { transport.disconnect() }

    try await transport.flush()
    #expect(sleeps.withLock { $0 } == [])
    try await transport.send(keys: [0x2B], sequence: 0)
    try await transport.flush()
    try await transport.flush()
    #expect(sleeps.withLock { $0 } == [DTUHIDTiming.drain])
  }

  // MARK: - Routing

  @Test
  func keysStayOnTheSoftwareKeyboardWithoutFullKeyboardAccess() throws {
    let connects = OSAllocatedUnfairLock(initialState: 0)
    let keyboard = SimulatorHardwareKeyboard(isWanted: { false }) {
      connects.withLock { $0 += 1 }
      throw SimulatorHIDError.dtuhidConnectionFailed
    }

    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == nil)
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == nil)
    #expect(connects.withLock { $0 } == 0)
  }

  @Test
  func onlyTabAndItsChordsGoToTheHardwareKeyboard() throws {
    let (keyboard, connects, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    // Arrows, letters and Space stay with the apps.
    for usage: UInt32 in [0x51, 0x04, 0x2C] {
      #expect(try keyboard.route(direction: .down, usage: usage)?.reports == nil)
      #expect(try keyboard.route(direction: .up, usage: usage)?.reports == nil)
    }
    #expect(connects.withLock { $0 } == 0)

    // Tab+H: Tab, then H while it is held, then both released.
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == [[0x2B]])
    #expect(try keyboard.route(direction: .down, usage: 0x0B)?.reports == [[0x2B, 0x0B]])
    #expect(try keyboard.route(direction: .up, usage: 0x0B)?.reports == [[0x2B]])
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == [[]])
    #expect(try keyboard.route(direction: .down, usage: 0x0B)?.reports == nil)
    #expect(connects.withLock { $0 } == 1)
  }

  @Test
  func modifiersAlreadyDownAreHeldWithTab() throws {
    let (keyboard, _, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    // Shift+Tab: Shift goes down on the software keyboard first.
    #expect(try keyboard.route(direction: .down, usage: 0xE1)?.reports == nil)
    // Shift goes down on the hardware keyboard before Tab, and comes up after it.
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == [[0xE1], [0xE1, 0x2B]])
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == [[0xE1], []])
    #expect(try keyboard.route(direction: .up, usage: 0xE1)?.reports == nil)
    // Shift is released, so the next Tab is a plain Tab.
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == [[0x2B]])
  }

  @Test
  func theSettingIsReadOnlyWhenItCanChangeWhereAKeyGoes() throws {
    let peer = Self.universalHID()
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let keyboard = SimulatorHardwareKeyboard(isWanted: {
      reads.withLock { $0 += 1 }
      return true
    }) {
      SimulatorKeyboardHIDTransport(channel: peer.channel())
    }
    defer { keyboard.disconnect() }

    // Text with no hardware keyboard attached never asks.
    for usage: UInt32 in [0x04, 0xE1, 0x05] {
      _ = try keyboard.route(direction: .down, usage: usage)
      _ = try keyboard.route(direction: .up, usage: usage)
    }
    #expect(reads.withLock { $0 } == 0)

    // Tab asks; once the keyboard is attached every key asks, so turning FKA off detaches it at once.
    _ = try keyboard.route(direction: .down, usage: 0x2B)
    _ = try keyboard.route(direction: .up, usage: 0x2B)
    _ = try keyboard.route(direction: .down, usage: 0x04)
    #expect(reads.withLock { $0 } == 3)
  }

  @Test
  func aKeyPressedAfterTabIsReleasedLeavesTheChord() throws {
    let (keyboard, _, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    // Tab, Shift while it is held, Tab released: Shift stays on the hardware keyboard until released.
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == [[0x2B]])
    #expect(try keyboard.route(direction: .down, usage: 0xE1)?.reports == [[0x2B, 0xE1]])
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == [[0xE1]])
    // An arrow pressed now is the apps', not a Full Keyboard Access command.
    #expect(try keyboard.route(direction: .down, usage: 0x51)?.reports == nil)
    #expect(try keyboard.route(direction: .up, usage: 0x51)?.reports == nil)
    #expect(try keyboard.route(direction: .up, usage: 0xE1)?.reports == [[]])
  }

  @Test
  func aMirroredModifierReleasedDuringTheChordLeavesBothKeyboards() throws {
    let (keyboard, _, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    // Shift↓ Tab↓ Shift↑ H↓: FKA gets Tab+H, not Shift+Tab+H.
    #expect(try keyboard.route(direction: .down, usage: 0xE1) == nil)
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.reports == [[0xE1], [0xE1, 0x2B]])
    let release = try #require(try keyboard.route(direction: .up, usage: 0xE1))
    #expect(release.reports == [[0x2B]])
    #expect(release.alsoSoftware)
    #expect(try keyboard.route(direction: .down, usage: 0x0B)?.reports == [[0x2B, 0x0B]])
    #expect(try keyboard.route(direction: .up, usage: 0x0B)?.reports == [[0x2B]])
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == [[]])
  }

  @Test
  func reportsAreNumberedInTheOrderTheyWereRouted() throws {
    let (keyboard, _, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    _ = try keyboard.route(direction: .down, usage: 0xE1)
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.firstSequence == 0)
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.firstSequence == 2)
    #expect(try keyboard.route(direction: .down, usage: 0x2B)?.firstSequence == 4)
  }

  @Test
  func aKeyboardThatCannotConnectLeavesLaterKeysOnTheSoftwareKeyboard() throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let keyboard = SimulatorHardwareKeyboard(isWanted: { true }) {
      attempts.withLock { $0 += 1 }
      throw SimulatorHIDError.dtuhidConnectionFailed
    }

    #expect(throws: SimulatorHIDError.self) { try keyboard.route(direction: .down, usage: 0x2B) }
    // The chord never began, so a letter is the apps' and Tab is tried again.
    #expect(try keyboard.route(direction: .down, usage: 0x04)?.reports == nil)
    #expect(throws: SimulatorHIDError.self) { try keyboard.route(direction: .down, usage: 0x2B) }
    #expect(attempts.withLock { $0 } == 2)
  }

  @Test
  func concurrentRoutesShareOneKeyboard() throws {
    let (keyboard, connects, peer) = makeRouter()
    defer { withExtendedLifetime(peer) { keyboard.disconnect() } }

    let keyboards = OSAllocatedUnfairLock(initialState: [ObjectIdentifier]())
    DispatchQueue.concurrentPerform(iterations: 8) { index in
      guard let route = try? keyboard.route(direction: .down, usage: index == 0 ? 0x2B : 0x0B + UInt32(index)) else { return }
      keyboards.withLock { $0.append(ObjectIdentifier(route.keyboard)) }
    }
    #expect(Set(keyboards.withLock { $0 }).count == 1)
    #expect(connects.withLock { $0 } >= 1)
  }

  @Test
  func hardwareKeyboardIsDetachedWhenNoLongerWanted() async throws {
    let peer = Self.universalHID()
    let wanted = OSAllocatedUnfairLock(initialState: true)
    let keyboard = SimulatorHardwareKeyboard(isWanted: { wanted.withLock { $0 } }) {
      SimulatorKeyboardHIDTransport(channel: peer.channel())
    }
    defer { keyboard.disconnect() }

    let route = try #require(try keyboard.route(direction: .down, usage: 0x2B))
    try await route.keyboard.send(keys: try #require(route.reports.first), sequence: route.firstSequence)
    _ = await peer.received(atLeast: 2)
    wanted.withLock { $0 = false }
    #expect(try keyboard.route(direction: .up, usage: 0x2B)?.reports == nil)
    let closed = await peer.closed(atLeast: 1)
    #expect(closed == 1)
  }

  @Test
  func digitizerTransportSendsTabButNotOtherKeysOrRemoteButtonsToTheHardwareKeyboard() async throws {
    let digitizer = SyntheticXPCServices().register(SimulatorDigitizerHIDTransport.serviceName) { _ in }
    let universal = Self.universalHID()
    let connection = SimulatorDTUHIDConnection(channel: digitizer.channel(), serviceName: SimulatorDigitizerHIDTransport.serviceName)
    let transport = SimulatorDigitizerHIDTransport(
      connection: connection,
      mainScreenSize: CGSize(width: 100, height: 200),
      mainScreenScale: 2,
      productFamily: .appleTV,
      hardwareKeyboard: SimulatorHardwareKeyboard(isWanted: { true }) { SimulatorKeyboardHIDTransport(channel: universal.channel()) })
    defer { transport.disconnect() }

    try await transport.sendKeyboard(direction: .down, keyCode: 0x2B)
    try await transport.sendKeyboard(direction: .up, keyCode: 0x2B)
    try await transport.sendKeyboard(direction: .down, keyCode: 0x51)
    try await transport.sendRemoteButton(direction: .down, button: .select)

    let keyboardMessages = await universal.received(atLeast: 3)
    #expect(keyboardMessages.map(Self.request) == ["createService", "send", "send"])
    let digitizerMessages = await digitizer.received(atLeast: 2)
    #expect(digitizerMessages.count == 2)
    for message in digitizerMessages {
      #expect(xpc_dictionary_get_string(message, "messageType").map { String(cString: $0) } == "IndigoKeyboardButtonEvent")
    }
  }

  @Test
  func aFailedHardwareSendLeavesLaterKeysOnTheSoftwareKeyboard() async throws {
    let digitizer = SyntheticXPCServices().register(SimulatorDigitizerHIDTransport.serviceName) { _ in }
    let universal = Self.universalHID(serviceID: 0x205)
    let transport = SimulatorDigitizerHIDTransport(
      connection: SimulatorDTUHIDConnection(channel: digitizer.channel(), serviceName: SimulatorDigitizerHIDTransport.serviceName),
      mainScreenSize: CGSize(width: 100, height: 200),
      mainScreenScale: 2,
      productFamily: .iPhone,
      hardwareKeyboard: SimulatorHardwareKeyboard(isWanted: { true }) { SimulatorKeyboardHIDTransport(channel: universal.channel()) })
    defer { transport.disconnect() }

    await #expect(throws: SimulatorHIDError.self) { try await transport.sendKeyboard(direction: .down, keyCode: 0x2B) }
    try await transport.sendKeyboard(direction: .down, keyCode: 0x04)

    let digitizerMessages = await digitizer.received(atLeast: 1)
    #expect(digitizerMessages.count == 1)
    #expect(xpc_dictionary_get_dictionary(digitizerMessages[0], "payload").map { xpc_dictionary_get_uint64($0, "usageCode") } == 0x04)
  }

  @Test
  func aMirroredModifierIsReleasedOnTheSoftwareKeyboardEvenWhenTheHardwareSendFails() async throws {
    let digitizer = SyntheticXPCServices().register(SimulatorDigitizerHIDTransport.serviceName) { _ in }
    let universal = Self.universalHID()
    let connected = OSAllocatedUnfairLock<SimulatorKeyboardHIDTransport?>(initialState: nil)
    let transport = SimulatorDigitizerHIDTransport(
      connection: SimulatorDTUHIDConnection(channel: digitizer.channel(), serviceName: SimulatorDigitizerHIDTransport.serviceName),
      mainScreenSize: CGSize(width: 100, height: 200),
      mainScreenScale: 2,
      productFamily: .iPhone,
      hardwareKeyboard: SimulatorHardwareKeyboard(isWanted: { true }) {
        let keyboard = SimulatorKeyboardHIDTransport(channel: universal.channel())
        connected.withLock { $0 = keyboard }
        return keyboard
      })
    defer { transport.disconnect() }

    try await transport.sendKeyboard(direction: .down, keyCode: 0xE1)
    try await transport.sendKeyboard(direction: .down, keyCode: 0x2B)
    // The hardware keyboard's connection is gone by the time Shift comes up.
    connected.withLock { $0 }?.disconnect()
    await #expect(throws: SimulatorHIDError.self) { try await transport.sendKeyboard(direction: .up, keyCode: 0xE1) }

    // Shift went down and came up on the software keyboard, whatever happened on the hardware one.
    let digitizerMessages = await digitizer.received(atLeast: 2)
    let states = digitizerMessages.compactMap { xpc_dictionary_get_dictionary($0, "payload") }.map {
      (xpc_dictionary_get_uint64($0, "usageCode"), xpc_dictionary_get_uint64($0, "state"))
    }
    #expect(states.map(\.0) == [0xE1, 0xE1])
    #expect(states.map(\.1) == [1, 2])
  }

  // MARK: - Full Keyboard Access setting

  @Test
  func fullKeyboardAccessIsReadFromTheGuestPreferences() throws {
    let dataDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("FKA-\(UUID().uuidString)")
    let preferences = dataDirectory.appendingPathComponent("Library/Preferences")
    try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dataDirectory) }
    let plist = preferences.appendingPathComponent("com.apple.Accessibility.plist")

    #expect(!SimulatorFullKeyboardAccessPreference.isEnabled(dataDirectory: dataDirectory.path))
    #expect(!SimulatorFullKeyboardAccessPreference.isEnabled(dataDirectory: nil))
    for (value, expected) in [(true, true), (false, false)] {
      let data = try PropertyListSerialization.data(
        fromPropertyList: ["FullKeyboardAccessEnabled": value], format: .binary, options: 0)
      try data.write(to: plist)
      #expect(SimulatorFullKeyboardAccessPreference.isEnabled(dataDirectory: dataDirectory.path) == expected)
    }
  }

  // MARK: - Helpers

  /// A synthetic universal HID service that answers `createService` with `serviceID`.
  private static func universalHID(serviceID: UInt64 = SimulatorKeyboardHIDTransport.serviceID) -> SyntheticXPCPeer {
    SyntheticXPCServices().register(SimulatorKeyboardHIDTransport.serviceName) { request in
      guard Self.request(request.message) == "createService" else { return }
      let reply = xpc_dictionary_create(nil, nil, 0)
      xpc_dictionary_set_uint64(reply, "serviceID", serviceID)
      request.reply(reply)
    }
  }

  /// A router that always wants the hardware keyboard, and counts how often it connects one. The peer
  /// is returned for the caller to keep alive.
  private func makeRouter() -> (SimulatorHardwareKeyboard, OSAllocatedUnfairLock<Int>, SyntheticXPCPeer) {
    let peer = Self.universalHID()
    let connects = OSAllocatedUnfairLock(initialState: 0)
    let keyboard = SimulatorHardwareKeyboard(isWanted: { true }) {
      connects.withLock { $0 += 1 }
      return SimulatorKeyboardHIDTransport(channel: peer.channel())
    }
    return (keyboard, connects, peer)
  }

  private static func request(_ message: xpc_object_t) -> String? {
    guard let payload = xpc_dictionary_get_dictionary(message, "payload") else { return nil }
    var name: String?
    xpc_dictionary_apply(payload) { key, _ in
      name = String(cString: key)
      return false
    }
    return name
  }

  private static func report(_ message: xpc_object_t) -> Data? {
    guard let arguments = xpc_dictionary_get_dictionary(message, "payload").flatMap({ xpc_dictionary_get_dictionary($0, "send") }) else {
      return nil
    }
    return data(xpc_dictionary_get_value(arguments, "_0"))
  }

  private func encode(_ request: UniversalHIDRequest) throws -> xpc_object_t {
    try XPCEncoder().encode(UniversalHIDMessage(payload: request))
  }

  private func dictionary(_ object: xpc_object_t, _ keys: String...) -> xpc_object_t? {
    keys.reduce(Optional(object)) { object, key in object.flatMap { xpc_dictionary_get_dictionary($0, key) } }
  }

  /// The value of a `CodableValue`-encoded property: `{"<type>": value}`.
  private func typed(_ properties: xpc_object_t, _ key: String, _ type: String) -> xpc_object_t? {
    xpc_dictionary_get_dictionary(properties, key).flatMap { xpc_dictionary_get_value($0, type) }
  }

  private func string(_ object: xpc_object_t?) -> String? {
    object.flatMap { xpc_string_get_string_ptr($0) }.map { String(cString: $0) }
  }
}

private func data(_ object: xpc_object_t?) -> Data? {
  guard let object, xpc_get_type(object) == XPC_TYPE_DATA, let bytes = xpc_data_get_bytes_ptr(object) else { return nil }
  return Data(bytes: bytes, count: xpc_data_get_length(object))
}

private struct KeyboardDrainSleeper: DTUHIDSleeper {
  var sleeps = OSAllocatedUnfairLock(initialState: [Duration]())
  /// Runs during the next sleep, as a send re-entering the actor would.
  var duringSleep = OSAllocatedUnfairLock<(@Sendable () async throws -> Void)?>(initialState: nil)

  func sleep(for duration: Duration) async throws {
    sleeps.withLock { $0.append(duration) }
    let action = duringSleep.withLock { action in
      defer { action = nil }
      return action
    }
    try await action?()
  }
}

extension UniversalHIDKeyboardReport: Equatable {
  public static func == (lhs: UniversalHIDKeyboardReport, rhs: UniversalHIDKeyboardReport) -> Bool {
    lhs.bytes == rhs.bytes
  }
}
