/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import FBSimulatorControl
import Foundation

/// Why the text of an entry may be truncated.
///
/// An entry has a reason only when its text comes from VoiceOver's short speech history, which keeps at most
/// `VoiceOverSpokenEntry.recordedTextLimit` UTF-16 code units of each entry, and the text is that long. The values are
/// stable: clients show them as they are.
public enum VoiceOverTruncationReason: String, CaseIterable, Sendable {
  /// VoiceOver announced it before idb started capturing.
  case beforeCapture = "before_capture"
  /// VoiceOver did not provide its full announcement, as for its "VoiceOver on" announcement.
  case notProvided = "not_provided"
  /// The full announcement did not arrive within the wait.
  case stillArriving = "still_arriving"
  /// VoiceOver gave the full announcement in a format that idb does not support, as for an iOS 27 alert.
  case unsupportedFormat = "unsupported_format"
  /// idb could not get VoiceOver's full announcements.
  case unavailable = "unavailable"
}

/// One thing VoiceOver spoke.
public struct VoiceOverSpeechEntry: Equatable, Sendable {
  /// The full text, VoiceOver's parts joined with ", " as its Caption Panel shows them; or, when VoiceOver's full
  /// output does not have the entry, the text from VoiceOver's speech history.
  public let text: String
  /// The parts VoiceOver composed, in order; empty when the text comes from the speech history.
  public let parts: [String]
  /// When VoiceOver logged it; nil when the text comes from the speech history.
  public let time: Date?
  /// Why the text may be truncated, or nil when it is whole.
  public let truncationReason: VoiceOverTruncationReason?

  public init(text: String, parts: [String], time: Date?, truncationReason: VoiceOverTruncationReason?) {
    self.text = text
    self.parts = parts
    self.time = time
    self.truncationReason = truncationReason
  }
}

/// What VoiceOver spoke, newest first.
public struct VoiceOverSpeech: Equatable, Sendable {
  public let entries: [VoiceOverSpeechEntry]

  public init(entries: [VoiceOverSpeechEntry]) {
    self.entries = entries
  }
}

/// Gives each entry of VoiceOver's spoken record the whole text of the output request VoiceOver logged for it.
///
/// VoiceOver records the parts of each request joined by spaces and cut to 64 UTF-16 code units, so a request belongs
/// to an entry when its parts, joined the same way, equal the entry's text or, for an entry of that length, begin
/// with it. Both lists are newest first and in the same order, so entries and requests are paired in order: an entry
/// never takes a request older than one an older entry took. Of those pairings, the merge takes one that pairs the
/// most entries, so one repeated text cannot take a request that belongs to another entry. An entry with no request
/// keeps the record's text: the log never decides the text of an entry it does not agree with.
///
/// A request in a form the reader does not know keeps its place in the log, and can stand for one entry in that place
/// that no readable request belongs to. That entry keeps the record's text, and the note blames the unknown form only
/// for such entries.
enum VoiceOverSpeechMerge {
  /// Which entries an identical text is given to when the pairing could go either way.
  ///
  /// A cut entry always gives way to an older entry: two announcements that share their first 64 code units can have
  /// different full texts, so the newer one keeps the record's text rather than take the other's. A request in an
  /// unknown form has no text to tell its entry by, so it goes to the newest entry that can take it.
  enum Tie {
    /// The older entries: a newer entry may still be waiting for its line from `log`.
    case olderEntries
    /// The newer entries: once no more lines are coming, an unpaired newer entry would have been logged.
    case newerEntries
  }

  /// Each readable pair outweighs any number of pairs with unreadable requests, since a record holds fewer entries.
  private static let readablePairWeight = 1_000

  /// What the reader knows about the entries that have no request, to say why their text may be truncated.
  struct Context: Equatable, Sendable {
    /// The index of the oldest run of entries that VoiceOver spoke before the stream started: entries at this index
    /// and older were in VoiceOver's record then.
    var preStreamStart: Int
    /// Whether the newest entry waited every poll for its line.
    var waitedOut: Bool
  }

  /// The latest `limit` entries of `record`. The whole record is paired, so an older entry can claim the request it
  /// belongs to even when it is not returned.
  static func merge(
    record: [VoiceOverSpokenEntry], log: VoiceOverOutputLogReader.Snapshot, tie: Tie, context: Context, limit: Int = .max
  ) -> VoiceOverSpeech {
    let pairs = pairing(record: record, items: log.items, tie: tie, pairable: context.preStreamStart)
    let entries = record.indices.prefix(limit).map { index -> VoiceOverSpeechEntry in
      let entry = record[index]
      let paired = pairs[index].map { log.items[$0] }
      if case let .request(request) = paired {
        return VoiceOverSpeechEntry(text: request.text, parts: request.parts, time: request.time, truncationReason: nil)
      }
      let reason = entry.mayBeCut ? truncationReason(at: index, paired: paired, status: log.status, context: context) : nil
      return VoiceOverSpeechEntry(text: entry.text, parts: [], time: nil, truncationReason: reason)
    }
    return VoiceOverSpeech(entries: entries)
  }

  /// Why the entry at `index`, which has no readable request, may be truncated. Exactly one reason fits each such entry.
  static func truncationReason(
    at index: Int, paired: VoiceOverOutputLogItem?, status: VoiceOverOutputLogReader.Status, context: Context
  ) -> VoiceOverTruncationReason {
    if case .unrecognized = paired {
      return .unsupportedFormat
    }
    guard case .reading = status else {
      return .unavailable
    }
    if index >= context.preStreamStart {
      return .beforeCapture
    }
    if index == 0, context.waitedOut {
      return .stillArriving
    }
    return .notProvided
  }

  /// The index where the entries that were in VoiceOver's record when the stream started begin: the first index from
  /// which the rest of `record` is the start of `preStream`. VoiceOver adds entries at the front of its record and drops
  /// the oldest, so those entries are the newest of `preStream`, in the same order.
  static func preStreamStart(of record: [String], preStream: [String]) -> Int {
    record.indices.first { start in
      let rest = record[start...]
      return rest.count <= preStream.count && rest.elementsEqual(preStream.prefix(rest.count))
    } ?? record.count
  }

  /// For each entry, the index of the log item paired with it, or nil: an in-order pairing that pairs the most entries
  /// with readable requests and then the most with unreadable ones, chosen by `tie`. Only the first `pairable`
  /// entries can be paired: the older ones were in the record before the stream started, so no line of it is theirs.
  static func pairing(record: [VoiceOverSpokenEntry], items: [VoiceOverOutputLogItem], tie: Tie, pairable: Int = .max) -> [Int?] {
    let entryCount = record.count
    let itemCount = items.count
    func weight(_ e: Int, _ i: Int) -> Int {
      guard e < pairable else {
        return 0
      }
      switch items[i] {
      case let .request(request):
        return belongs(request, to: record[e]) ? readablePairWeight : 0
      case .unrecognized:
        return 1
      }
    }
    // best[e][i]: the heaviest pairing of entries e... and items i..., in order.
    var best = Array(repeating: Array(repeating: 0, count: itemCount + 1), count: entryCount + 1)
    for e in stride(from: entryCount - 1, through: 0, by: -1) {
      for i in stride(from: itemCount - 1, through: 0, by: -1) {
        let w = weight(e, i)
        best[e][i] = max(w > 0 ? best[e + 1][i + 1] + w : 0, best[e + 1][i], best[e][i + 1])
      }
    }
    var pairs = [Int?](repeating: nil, count: entryCount)
    var e = 0
    var i = 0
    while e < entryCount, i < itemCount {
      let w = weight(e, i)
      let canPair = w > 0 && best[e][i] == best[e + 1][i + 1] + w
      // A cut entry gives way to an older one only for a readable request: its full text can differ after the cut. An
      // item in an unknown form has no text to compare.
      let olderFirst = items[i].isRequest && (tie == .olderEntries || record[e].mayBeCut)
      if olderFirst, best[e][i] == best[e + 1][i] {
        e += 1
      } else if canPair {
        pairs[e] = i
        e += 1
        i += 1
      } else if best[e][i] == best[e][i + 1] {
        i += 1
      } else {
        e += 1
      }
    }
    return pairs
  }

  static func belongs(_ request: VoiceOverOutputRequest, to entry: VoiceOverSpokenEntry) -> Bool {
    let recorded = Array(entry.text.utf16)
    let logged = Array(request.recordText.utf16)
    if recorded.count >= VoiceOverSpokenEntry.recordedTextLimit {
      // A cut through a surrogate pair leaves half a character, which reaches the host as U+FFFD.
      let whole = recorded.last == 0xFFFD ? Array(recorded.dropLast()) : recorded
      return logged.starts(with: whole)
    }
    return logged == recorded
  }
}

extension Simulator {

  /// What VoiceOver spoke, newest first: at most `limit` entries of VoiceOver's spoken record, each with the whole
  /// text of the output request VoiceOver logged for it when the log has it.
  ///
  /// Reading VoiceOver's log starts with `startReadingVoiceOverSpeech()` or, failing that, on the first call that finds
  /// VoiceOver on, so speech before it has only the record's text. The record is read by the companion's own in-simulator reader.
  public func voiceOverSpeech(limit: Int) async throws -> VoiceOverSpeech {
    guard limit >= 1 else {
      throw VoiceOverSpeechError.invalidLimit(limit)
    }
    let record: [VoiceOverSpokenEntry]
    do {
      record = try await uiAutomation(backend: UIAutomationBackend(resolvedName: .axBridgeExclusive)).voiceOverSpeech()
    } catch let error as AXBridgeError {
      switch error {
      case .voiceOverOff, .voiceOverNotAnswering:
        // As the VoiceOver cursor read reports them.
        throw error
      default:
        throw VoiceOverSpeechError(reading: error, logger: logger)
      }
    } catch let error as AccessibilityError {
      logger.error().log("Reading what VoiceOver spoke failed: \(error)")
      guard case .serviceNotAnswering = error else {
        throw VoiceOverSpeechError.readFailed(error.localizedDescription)
      }
      // Its own description names the bridge's internals; the full error is in the log above.
      throw VoiceOverSpeechError.simulatorNotResponding
    }
    // Started once VoiceOver has answered with its record, so a read while VoiceOver is off starts no stream.
    let log = voiceOverOutputLog
    let startedStream = await log.startIfNeeded()
    let speech = try await log.speech(record: record, limit: limit, startedStream: startedStream)
    let sources = speech.entries.map { entry in
      entry.time != nil ? "log" : "record(\(entry.truncationReason?.rawValue ?? "whole"))"
    }
    logger.debug().log("VoiceOver speech: \(speech.entries.count) entries, from \(sources.joined(separator: ", "))")
    return speech
  }

  /// Starts reading VoiceOver's log before VoiceOver turns on, so that what VoiceOver speaks from the start has its
  /// whole text. Returns at once: the stream starts in the background.
  ///
  /// When VoiceOver's stored preference shows it already on, this is the same as the start on the first call.
  ///
  /// Returns true when VoiceOver was off, so the stream is for the change that turns it on: a caller whose change
  /// fails undoes it with `stopReadingVoiceOverSpeech()`. A stream that was reading for VoiceOver already on is kept.
  @discardableResult
  public func startReadingVoiceOverSpeech() -> Bool {
    let log = voiceOverOutputLog
    // Read now, so that a stop before the task runs cancels this start.
    let (stops, stoppedSinceStart) = log.stopState
    // The preferences file can lag a change by seconds, so a stop for VoiceOver turning off counts first. A file that
    // cannot be read says nothing.
    let beforeVoiceOver = stoppedSinceStart || storedVoiceOverEnabled == false
    Task {
      await log.startIfNeeded(beforeVoiceOver: beforeVoiceOver, unlessStoppedSince: stops)
    }
    return beforeVoiceOver
  }

  /// Stops reading VoiceOver's log, as when VoiceOver turns off. The next read or start begins it again.
  public func stopReadingVoiceOverSpeech() {
    voiceOverOutputLog.stop()
  }

  /// One per simulator, so the log is read across calls.
  var voiceOverOutputLog: VoiceOverOutputLogReader {
    commandCache.resolve {
      let logger = self.logger
      return VoiceOverOutputLogReader(
        startStream: { [weak self] arguments, consumer in
          guard let self else {
            throw VoiceOverSpeechError.simulatorReleased
          }
          return try await self.log.tail(arguments: arguments, consumer: consumer)
        },
        didStop: { reason in
          logger.info().log("Stopped reading VoiceOver's output: \(reason)")
        })
    }
  }

  /// VoiceOver's preference as the simulator's preferences file stores it, read on the host so that nothing is sent to
  /// the simulator, or nil when it cannot be read. The simulator writes the file some seconds after a change.
  private var storedVoiceOverEnabled: Bool? {
    guard let dataDirectory else {
      return nil
    }
    let url = URL(fileURLWithPath: dataDirectory).appendingPathComponent("Library/Preferences/com.apple.Accessibility.plist")
    return NSDictionary(contentsOf: url)?["VoiceOverTouchEnabled"] as? Bool
  }
}

extension VoiceOverOutputLogReader {
  /// How long the newest entry waits for its line from `log`: `polls` rounds of `pollInterval`, 1 s in all.
  static let pollInterval = Duration.milliseconds(50)
  static let polls = 20

  /// At most `limit` entries of `record`, each with its logged request when the log has it.
  ///
  /// VoiceOver can record a request a moment before `log` delivers its line, so while the newest entry has no request,
  /// a repeated text goes to the older entry and the newest waits up to `polls` rounds of `sleep` for its own line. It
  /// does not wait when no line for it can arrive: on the call that started the stream, when the newest entry was in
  /// the record before the stream started, for VoiceOver's start-up announcement, and when the record is unchanged
  /// since this stream's last read, which already waited for or found the newest line.
  func speech(
    record: [VoiceOverSpokenEntry],
    limit: Int,
    startedStream: Bool,
    polls: Int = polls,
    sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws -> VoiceOverSpeech {
    let texts = record.map(\.text)
    let known = prepare(record: texts)
    var waitedOut = false
    if !startedStream, known.preStreamStart > 0, !known.startAnnouncement, !readLast(texts) {
      var round = 0
      // An entry paired with a request in an unknown form has its line too, so only an unpaired entry waits.
      while case .reading = snapshot.status,
        VoiceOverSpeechMerge.pairing(record: record, items: snapshot.items, tie: .olderEntries, pairable: known.preStreamStart).first == .some(nil)
      {
        guard round < polls else {
          waitedOut = true
          break
        }
        try await sleep(Self.pollInterval)
        round += 1
      }
    }
    let context = VoiceOverSpeechMerge.Context(preStreamStart: known.preStreamStart, waitedOut: waitedOut)
    let speech = VoiceOverSpeechMerge.merge(record: record, log: snapshot, tie: .newerEntries, context: context, limit: limit)
    remember(texts)
    return speech
  }
}

/// Why idb could not read what VoiceOver spoke.
///
/// VoiceOver being off or still starting is not one of these: the read throws `AXBridgeError.voiceOverOff` and
/// `.voiceOverNotAnswering`, as the VoiceOver cursor read does.
public enum VoiceOverSpeechError: Error, LocalizedError, Equatable {
  /// The simulator did not answer the read in time.
  case simulatorNotResponding
  /// The read failed for another reason, with what went wrong.
  case readFailed(String)
  case invalidLimit(Int)
  case simulatorReleased

  public var errorDescription: String? {
    switch self {
    case .simulatorNotResponding:
      return "The simulator did not respond in time. Try again."
    case let .readFailed(message):
      return "idb could not read VoiceOver's announcements: \(message)"
    case let .invalidLimit(limit):
      return "the number of VoiceOver speech entries must be at least 1 (got \(limit))"
    case .simulatorReleased:
      return "the simulator was released before idb could read VoiceOver's announcements"
    }
  }

  /// A failure of the in-simulator reader, in words that name no part of idb. A failure of the reader itself, rather
  /// than of VoiceOver, is logged in full.
  init(reading error: AXBridgeError, logger: any ControlCoreLogger) {
    switch error {
    case let .guestFailure(message):
      self = .readFailed(message)
    default:
      logger.error().log("Reading what VoiceOver spoke failed: \(error)")
      self = .readFailed("idb_companion could not reach the simulator. Restart idb_companion and try again.")
    }
  }
}
