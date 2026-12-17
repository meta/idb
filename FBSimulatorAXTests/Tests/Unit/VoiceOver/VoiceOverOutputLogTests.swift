/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import FBSimulatorAX
import Foundation
import Testing

/// What `log stream` wrote for VoiceOver's output requests on an iOS 27.0 simulator while VoiceOver moved through a test
/// app, with each event cut to the fields the reader uses: its header, nine element descriptions, two sound-only
/// requests, a screen change and an announcement.
let voiceOverOutputLogSample = #"""
  Filtering the log data using "process == "vot" AND category == "VOTCommon" AND composedMessage CONTAINS "OutputRequest""
  {"timestamp":"2026-12-09 15:29:58.321819+0000","eventMessage":"SEND req:[0x10712c700] OutputRequest:\nAction: 'Account settings'\nAction: 'Heading'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:04.012920+0000","eventMessage":"SEND req:[0x10712c7e0] OutputRequest:\nAction: 'Save'\nAction: 'Button'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:09.068162+0000","eventMessage":"SEND req:[0x10712c9a0] OutputRequest:\nAction: 'Delete'\nAction: 'dimmed'\nAction: 'Button'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:13.984039+0000","eventMessage":"SEND req:[0x10712ca80] OutputRequest:\nAction: 'Share'\nAction: 'Button'\nAction: ''\nAction: 'Sends the document to a contact'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:18.938993+0000","eventMessage":"SEND req:[0x10712c8c0] OutputRequest:\nAction: 'Notifications'\nAction: 'Switch button'\nAction: 'on'\nAction: ''\nAction: 'Double-tap to toggle setting.'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:23.850725+0000","eventMessage":"SEND req:[0x10712cb60] OutputRequest:\nAction: 'Volume'\nAction: '50 percent'\nAction: 'adjustable'\nAction: ''\nAction: 'Swipe up or down with one finger to adjust the value.'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:28.878649+0000","eventMessage":"SEND req:[0x10712cc40] OutputRequest:\nAction: 'Message from Alex'\nAction: ''\nAction: 'Actions available'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:33.869272+0000","eventMessage":"SEND req:[0x10712d180] OutputRequest:\nAction: 'Brightness'\nAction: '30%'\nAction: 'adjustable'\nAction: ''\nAction: 'Swipe up or down with one finger to adjust the value.'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:38.794214+0000","eventMessage":"SEND req:[0x10712d0a0] OutputRequest:\nAction: 'Export'\nAction: 'Button'\nAction: ''\nAction: 'Exports the report as a PDF file and attaches it to a new email message'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:44.008807+0000","eventMessage":"SEND req:[0x10712c460] OutputRequest:","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:44.037020+0000","eventMessage":"SEND req:[0x10712c380] OutputRequest:","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:46.606608+0000","eventMessage":"SEND req:[0x10712c700] OutputRequest:\nAction: 'VO Spike'\nAction: 'Account settings'\nAction: 'Heading'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  {"timestamp":"2026-12-09 15:30:49.986875+0000","eventMessage":"SEND req:[0x10712c7e0] OutputRequest:\nAction: 'Your changes were saved to the cloud and will sync to your other devices shortly.'","formatString":"SEND req:%@","processID":95382,"category":"VOTCommon","subsystem":"com.apple.Accessibility","messageType":"Debug","eventType":"logEvent"}
  """#

private func sampleLines() -> [String] {
  voiceOverOutputLogSample.components(separatedBy: "\n")
}

private func event(message: String, format: String = "SEND req:%@", timestamp: String = "2026-12-09 15:29:58.321819+0000", pid: Double = 95382) -> String {
  let object: [String: Any] = ["timestamp": timestamp, "eventMessage": message, "formatString": format, "processID": pid]
  return String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
}

@Suite
struct VoiceOverOutputLogTests {
  @Test
  func theSampleReadsAsVoiceOversParts() {
    let parsed = sampleLines().map(VoiceOverOutputLog.parse)
    #expect(parsed.first == .ignored)
    let texts = parsed.compactMap { line -> String? in
      guard case let .request(request) = line else { return nil }
      return request.text
    }
    #expect(
      texts == [
        "Account settings, Heading",
        "Save, Button",
        "Delete, dimmed, Button",
        "Share, Button, Sends the document to a contact",
        "Notifications, Switch button, on, Double-tap to toggle setting.",
        "Volume, 50 percent, adjustable, Swipe up or down with one finger to adjust the value.",
        "Message from Alex, Actions available",
        "Brightness, 30%, adjustable, Swipe up or down with one finger to adjust the value.",
        "Export, Button, Exports the report as a PDF file and attaches it to a new email message",
        "VO Spike, Account settings, Heading",
        "Your changes were saved to the cloud and will sync to your other devices shortly.",
      ])
    #expect(parsed.filter { $0 == .soundOnly(processIdentifier: 95382) }.count == 2)
  }

  @Test
  func eachRequestKeepsItsPartsTimeAndProcess() {
    guard case let .request(request) = VoiceOverOutputLog.parse(sampleLines()[4]) else {
      Issue.record("expected a request")
      return
    }
    #expect(request.parts == ["Share", "Button", "Sends the document to a contact"])
    #expect(abs(request.time.timeIntervalSince1970 - 1_796_830_213.984039) < 0.000_001)
    #expect(request.processIdentifier == 95382)
  }

  @Test
  func anApostropheInAPartIsKept() {
    let line = event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Don't save'\nAction: 'Button'")
    guard case let .request(request) = VoiceOverOutputLog.parse(line) else {
      Issue.record("expected a request")
      return
    }
    #expect(request.parts == ["Don't save", "Button"])
    #expect(request.processIdentifier == 95382)
  }

  @Test(arguments: [
    // A part with a line break in it: the parts cannot be told apart.
    (event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Two\nlines'"), "SEND req:[0x1] OutputRequest: / Action: 'Two / lines'"),
    // A line of another kind.
    (event(message: "SEND req:[0x1] OutputRequest:\nSound: 'ElementBorder'"), "SEND req:[0x1] OutputRequest: / Sound: 'ElementBorder'"),
    // A system alert on iOS 27.0, whose request carries a line of flags.
    (
      event(message: "SEND req:[0x10b0efb80] OutputRequest:\nAction: 'Alert!'\nCannot be interrupted, Interrupts everything"),
      "SEND req:[0x10b0efb80] OutputRequest: / Action: 'Alert!' / Cannot be interrupted, Interrupts everything"
    ),
    // Another message with the same words.
    (event(message: "RECEIVED OutputRequest:\nAction: 'Save'"), "RECEIVED OutputRequest: / Action: 'Save'"),
    // Another format.
    (event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Save'", format: "SEND %@"), "SEND req:[0x1] OutputRequest: / Action: 'Save'"),
    // A process identifier that does not fit in `Int32`.
    (event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Save'", pid: 4_294_967_296), "SEND req:[0x1] OutputRequest: / Action: 'Save'"),
    // A process identifier that is not a whole number.
    (event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Save'", pid: 1.5), "SEND req:[0x1] OutputRequest: / Action: 'Save'"),
    // A timestamp in another form.
    (
      event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Save'", timestamp: "09/12/2026 15:29:58"),
      "SEND req:[0x1] OutputRequest: / Action: 'Save'"
    ),
  ])
  func aRequestInAnotherFormIsReportedByItsMessage(_ line: String, _ reported: String) {
    guard case let .unrecognized(text, _) = VoiceOverOutputLog.parse(line) else {
      Issue.record("expected an unrecognised line")
      return
    }
    #expect(text == reported)
  }

  @Test
  func anUnrecognisedRequestKeepsItsProcessWhenTheEventHasOne() {
    let flags = event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Alert!'\nCannot be interrupted, Interrupts everything")
    #expect(
      VoiceOverOutputLog.parse(flags)
        == .unrecognized("SEND req:[0x1] OutputRequest: / Action: 'Alert!' / Cannot be interrupted, Interrupts everything", processIdentifier: 95382))
    let outOfRange = event(message: "SEND req:[0x1] OutputRequest:\nAction: 'Save'", pid: 4_294_967_296)
    #expect(VoiceOverOutputLog.parse(outOfRange) == .unrecognized("SEND req:[0x1] OutputRequest: / Action: 'Save'", processIdentifier: nil))
  }

  @Test
  func aLineThatIsNotJSONIsReportedAsItIs() {
    #expect(VoiceOverOutputLog.parse("{not json") == .unrecognized("{not json", processIdentifier: nil))
  }

  @Test
  func theLogTimestampBecomesTheInstantItNames() throws {
    let utc = try #require(VoiceOverOutputLog.date(fromLogTimestamp: "2026-12-09 15:29:58.321819+0000"))
    #expect(abs(utc.timeIntervalSince1970 - 1_796_830_198.321819) < 0.000_001)
    let pacific = try #require(VoiceOverOutputLog.date(fromLogTimestamp: "2026-12-09 07:29:58.321819-0800"))
    #expect(abs(pacific.timeIntervalSince(utc)) < 0.000_001, "the same instant in another offset")
    #expect(VoiceOverOutputLog.date(fromLogTimestamp: "2026-12-09T15:29:58Z") == nil)
  }

  @Test
  func theStreamAsksOnlyForVoiceOversOutputRequests() {
    #expect(VoiceOverOutputLog.streamArguments.prefix(5) == ["stream", "--level", "debug", "--style", "ndjson"])
    #expect(VoiceOverOutputLog.predicate.contains(#"process == "vot""#))
    #expect(VoiceOverOutputLog.predicate.contains(#"category == "VOTCommon""#))
  }
}

@Suite
struct VoiceOverOutputRequestBufferTests {
  private func request(_ text: String, pid: Int32 = 1) -> VoiceOverOutputLogLine {
    .request(VoiceOverOutputRequest(time: Date(timeIntervalSince1970: 1), parts: [text], processIdentifier: pid))
  }

  @Test
  func requestsAreKeptNewestFirst() {
    var buffer = VoiceOverOutputRequestBuffer()
    buffer.receive(request("first"))
    buffer.receive(request("second"))
    #expect(buffer.requests.map(\.text) == ["second", "first"])
  }

  @Test
  func onlyTheLatestHundredAreKept() {
    var buffer = VoiceOverOutputRequestBuffer()
    for index in 0..<150 {
      buffer.receive(request("\(index)"))
    }
    #expect(buffer.requests.count == VoiceOverOutputRequestBuffer.capacity)
    #expect(buffer.requests.first?.text == "149")
    #expect(buffer.requests.last?.text == "50")
  }

  @Test
  func aNewVoiceOverProcessStartsAgain() {
    var buffer = VoiceOverOutputRequestBuffer()
    #expect(buffer.receive(request("old", pid: 1)) == .none)
    buffer.receive(.unrecognized("odd", processIdentifier: nil))
    #expect(buffer.receive(.soundOnly(processIdentifier: 2)) == .voiceOverRestarted)
    #expect(buffer.items.isEmpty)
    buffer.receive(request("new", pid: 2))
    #expect(buffer.requests.map(\.text) == ["new"])
  }

  @Test
  func anUnrecognisedRequestKeepsItsPlace() {
    var buffer = VoiceOverOutputRequestBuffer()
    buffer.receive(request("first"))
    buffer.receive(.unrecognized("odd", processIdentifier: nil))
    buffer.receive(request("last"))
    buffer.receive(.ignored)
    #expect(
      buffer.items.map { item -> String in
        switch item {
        case let .request(request): return request.text
        case let .unrecognized(text): return "?" + text
        }
      } == ["last", "?odd", "first"])
    #expect(buffer.requests.map(\.text) == ["last", "first"])
  }

  @Test
  func anUnrecognisedRequestFromANewVoiceOverProcessStartsAgain() {
    var buffer = VoiceOverOutputRequestBuffer()
    buffer.receive(request("old", pid: 1))
    #expect(buffer.receive(.unrecognized("alert", processIdentifier: 2)) == .voiceOverRestarted)
    #expect(buffer.requests.isEmpty)
    #expect(buffer.items == [.unrecognized("alert")])
    #expect(buffer.receive(.unrecognized("alert", processIdentifier: 2)) == .none)
    #expect(buffer.receive(.unrecognized("no process", processIdentifier: nil)) == .none)
    #expect(buffer.items.count == 3)
  }
}
