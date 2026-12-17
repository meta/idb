/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

/// One output request VoiceOver logged: what it asked its speech engine to say, in the parts VoiceOver composed.
public struct VoiceOverOutputRequest: Equatable, Sendable {
  /// When VoiceOver logged it.
  public let time: Date
  /// The non-empty parts, in order: label, role, state, value, hint and so on, as VoiceOver composed them.
  public let parts: [String]
  /// The VoiceOver process (`vot`) that logged it.
  public let processIdentifier: Int32

  public init(time: Date, parts: [String], processIdentifier: Int32) {
    self.time = time
    self.parts = parts
    self.processIdentifier = processIdentifier
  }

  /// The parts as VoiceOver's Caption Panel shows them.
  public var text: String {
    parts.joined(separator: ", ")
  }

  /// The parts as VoiceOver's own spoken record joins them.
  var recordText: String {
    parts.joined(separator: " ")
  }
}

/// What one line of the log stream holds.
enum VoiceOverOutputLogLine: Equatable {
  case request(VoiceOverOutputRequest)
  /// An output request with no text: VoiceOver played only a sound.
  case soundOnly(processIdentifier: Int32)
  /// An output request in a form this reader does not know, with its message on one line (or the line, when it is
  /// not JSON), so that it is reported rather than read as text it may not be, and the VoiceOver process that logged
  /// it when the event names one.
  case unrecognized(String, processIdentifier: Int32?)
  /// Not an event: the stream's own header.
  case ignored
}

/// VoiceOver's log of its output requests in the simulator, as `log stream` reports it.
///
/// VoiceOver (`vot`) logs each output request at debug level in category `VOTCommon` of subsystem
/// `com.apple.Accessibility`, with the format `SEND req:%@`, as a header line followed by one `Action: '<part>'` line
/// per part. The simulator does not redact it. This is a debug log rather than an interface, so every line is checked
/// against that form and anything else is reported as unrecognised.
enum VoiceOverOutputLog {
  static let predicate = #"process == "vot" AND category == "VOTCommon" AND eventMessage CONTAINS "OutputRequest""#

  /// The `log` arguments that stream VoiceOver's output requests as JSON, one event per line.
  static let streamArguments = ["stream", "--level", "debug", "--style", "ndjson", "--predicate", predicate]

  private static let format = "SEND req:%@"
  private static let partPrefix = "Action: '"
  private static let partSuffix = "'"

  /// The fields of one `log stream --style ndjson` event that the reader uses. A field that is missing or has another
  /// type is nil, so the line is reported with what it has rather than not at all.
  private struct Event: Decodable {
    let eventMessage: String?
    let formatString: String?
    let timestamp: String?
    let processIdentifier: Int32?

    enum CodingKeys: String, CodingKey {
      case eventMessage
      case formatString
      case timestamp
      case processIdentifier = "processID"
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      eventMessage = try? container.decode(String.self, forKey: .eventMessage)
      formatString = try? container.decode(String.self, forKey: .formatString)
      timestamp = try? container.decode(String.self, forKey: .timestamp)
      // A process identifier that is not a whole number that fits in `Int32` is not one.
      processIdentifier = try? container.decode(Int32.self, forKey: .processIdentifier)
    }
  }

  static func parse(_ line: String) -> VoiceOverOutputLogLine {
    guard line.hasPrefix("{") else {
      return .ignored
    }
    guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)), let message = event.eventMessage else {
      return .unrecognized(line, processIdentifier: nil)
    }
    let unrecognized = VoiceOverOutputLogLine.unrecognized(
      message.replacingOccurrences(of: "\n", with: " / "), processIdentifier: event.processIdentifier)
    guard event.formatString == format,
      let timestamp = event.timestamp,
      let time = date(fromLogTimestamp: timestamp),
      let processIdentifier = event.processIdentifier
    else {
      return unrecognized
    }
    var lines = message.components(separatedBy: "\n")
    let header = lines.removeFirst()
    guard header.hasPrefix("SEND req:"), header.hasSuffix(" OutputRequest:") else {
      return unrecognized
    }
    var parts: [String] = []
    for partLine in lines {
      guard partLine.hasPrefix(partPrefix), partLine.hasSuffix(partSuffix), partLine.count >= partPrefix.count + partSuffix.count else {
        // A part with a line break in it, or a line of another kind: the parts cannot be told apart reliably.
        return unrecognized
      }
      let part = String(partLine.dropFirst(partPrefix.count).dropLast(partSuffix.count))
      if !part.isEmpty {
        parts.append(part)
      }
    }
    guard !parts.isEmpty else {
      return .soundOnly(processIdentifier: processIdentifier)
    }
    return .request(VoiceOverOutputRequest(time: time, parts: parts, processIdentifier: processIdentifier))
  }

  /// The instant a log timestamp such as `2026-12-09 15:29:58.321819+0000` names; nil for any other form.
  static func date(fromLogTimestamp timestamp: String) -> Date? {
    let pattern = /^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})(\.\d{1,9})?([+-])(\d{2})(\d{2})$/
    guard let match = timestamp.wholeMatch(of: pattern),
      let offsetHours = Int(match.9),
      let offsetMinutes = Int(match.10),
      let zone = TimeZone(secondsFromGMT: (match.8 == "-" ? -1 : 1) * (offsetHours * 3600 + offsetMinutes * 60))
    else {
      return nil
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let components = DateComponents(
      year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4), minute: Int(match.5), second: Int(match.6))
    guard let whole = calendar.date(from: components) else {
      return nil
    }
    return whole.addingTimeInterval(match.7.flatMap { Double("0\($0)") } ?? 0)
  }
}

/// One output request in the log, in its place among the others.
enum VoiceOverOutputLogItem: Equatable, Sendable {
  case request(VoiceOverOutputRequest)
  /// A request in a form this reader does not know, with what `VoiceOverOutputLogLine.unrecognized` reports of it.
  case unrecognized(String)

  var isRequest: Bool {
    if case .request = self {
      return true
    }
    return false
  }
}

/// The latest output requests VoiceOver logged, newest first, with those that could not be read in their places.
struct VoiceOverOutputRequestBuffer: Sendable {
  static let capacity = 100

  /// Newest first.
  private(set) var items: [VoiceOverOutputLogItem] = []
  private var processIdentifier: Int32?

  /// The requests that could be read, newest first.
  var requests: [VoiceOverOutputRequest] {
    items.compactMap { item in
      guard case let .request(request) = item else {
        return nil
      }
      return request
    }
  }

  enum Change: Equatable {
    case none
    /// A new VoiceOver process logged, so the buffer started again.
    case voiceOverRestarted
  }

  @discardableResult
  mutating func receive(_ line: VoiceOverOutputLogLine) -> Change {
    switch line {
    case let .request(request):
      let change = follow(request.processIdentifier)
      insert(.request(request))
      return change
    case let .soundOnly(processIdentifier):
      return follow(processIdentifier)
    case let .unrecognized(text, processIdentifier):
      // A request from a new VoiceOver process starts the buffer again even when it cannot be read.
      let change = processIdentifier.map { follow($0) } ?? .none
      insert(.unrecognized(text))
      return change
    case .ignored:
      return .none
    }
  }

  private mutating func insert(_ item: VoiceOverOutputLogItem) {
    items.insert(item, at: 0)
    if items.count > Self.capacity {
      items.removeLast()
    }
  }

  /// A request from another VoiceOver process means VoiceOver restarted, and its own record started again with it.
  private mutating func follow(_ processIdentifier: Int32) -> Change {
    defer { self.processIdentifier = processIdentifier }
    guard let current = self.processIdentifier, current != processIdentifier else {
      return .none
    }
    items.removeAll()
    return .voiceOverRestarted
  }
}
