/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
@testable import FBSimulatorAX
@testable import FBSimulatorControl
import Foundation
import Testing
import os

/// A logged request, `time` seconds after 1970.
private func logged(_ parts: [String], time: TimeInterval = 1_796_830_200) -> VoiceOverOutputRequest {
  VoiceOverOutputRequest(time: Date(timeIntervalSince1970: time), parts: parts, processIdentifier: 7)
}

extension VoiceOverSpeechEntry {
  /// `time` as seconds after 1970.
  fileprivate var seconds: TimeInterval? { time?.timeIntervalSince1970 }
}

private func reading(_ requests: [VoiceOverOutputRequest]) -> VoiceOverOutputLogReader.Snapshot {
  reading(items: requests.map { .request($0) })
}

private func reading(items: [VoiceOverOutputLogItem]) -> VoiceOverOutputLogReader.Snapshot {
  .init(items: items, status: .reading(since: "2026-12-09T15:00:00.000Z"))
}

private extension VoiceOverSpeechEntry {
  /// Whether the text comes from VoiceOver's log, which gives every logged entry its time.
  var fromLog: Bool { time != nil }
}

/// No entry from before the stream, and no wait.
private func merge(
  record: [VoiceOverSpokenEntry], log: VoiceOverOutputLogReader.Snapshot, tie: VoiceOverSpeechMerge.Tie,
  context: VoiceOverSpeechMerge.Context? = nil, limit: Int = .max
) -> VoiceOverSpeech {
  VoiceOverSpeechMerge.merge(
    record: record, log: log, tie: tie, context: context ?? .init(preStreamStart: record.count, waitedOut: false), limit: limit)
}

@Suite
struct VoiceOverSpeechMergeTests {
  private let longHint = "Export Button Exports the report as a PDF file and attaches it t"

  @Test
  func anEntryTakesTheWholeTextAndPartsOfItsRequest() {
    let speech = merge(
      record: [VoiceOverSpokenEntry(text: "Delete dimmed Button")],
      log: reading([logged(["Delete", "dimmed", "Button"], time: 1_796_830_209.068)]), tie: .newerEntries)
    #expect(
      speech.entries == [
        VoiceOverSpeechEntry(
          text: "Delete, dimmed, Button", parts: ["Delete", "dimmed", "Button"], time: Date(timeIntervalSince1970: 1_796_830_209.068), truncationReason: nil)
      ])
  }

  @Test
  func anEntryVoiceOverCutTakesTheRequestItBeginsWith() {
    let parts = ["Export", "Button", "Exports the report as a PDF file and attaches it to a new email message"]
    let speech = merge(record: [VoiceOverSpokenEntry(text: longHint)], log: reading([logged(parts)]), tie: .newerEntries)
    #expect(speech.entries.first?.text == "Export, Button, Exports the report as a PDF file and attaches it to a new email message")
    #expect(speech.entries.first?.fromLog == true)
    #expect(speech.entries.first?.truncationReason == nil)
  }

  @Test
  func aShortEntryNeedsAnExactMatch() {
    let speech = merge(record: [VoiceOverSpokenEntry(text: "Save")], log: reading([logged(["Save", "Button"])]), tie: .newerEntries)
    #expect(speech.entries.first?.fromLog == false)
    #expect(speech.entries.first?.text == "Save")
  }

  @Test
  func aCutInsideACharacterStillMatchesByCodeUnits() {
    // VoiceOver cuts after 64 UTF-16 code units, which can split a character's surrogate pair; the half left over
    // decodes as U+FFFD.
    let whole = String(repeating: "a", count: 63) + "\u{1F600} done"
    let cut = String(decoding: Array(whole.utf16.prefix(64)), as: UTF16.self)
    let speech = merge(record: [VoiceOverSpokenEntry(text: cut)], log: reading([logged([whole])]), tie: .newerEntries)
    #expect(speech.entries.first?.fromLog == true)
  }

  @Test
  func entriesTakeRequestsInOrderSoRepeatsPairUp() {
    let record = [
      VoiceOverSpokenEntry(text: "Save Button"),
      VoiceOverSpokenEntry(text: "Delete dimmed Button"),
      VoiceOverSpokenEntry(text: "Save Button"),
    ]
    let requests = [
      logged(["Save", "Button"], time: 3), logged(["Delete", "dimmed", "Button"], time: 2), logged(["Save", "Button"], time: 1),
    ]
    let speech = merge(record: record, log: reading(requests), tie: .newerEntries)
    #expect(speech.entries.map(\.seconds) == [3, 2, 1])
  }

  @Test(arguments: [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries])
  func aNewestEntryNotYetLoggedDoesNotTakeAnOlderRepeat(_ tie: VoiceOverSpeechMerge.Tie) {
    let record = [
      VoiceOverSpokenEntry(text: "Save Button"),
      VoiceOverSpokenEntry(text: "Delete dimmed Button"),
      VoiceOverSpokenEntry(text: "Save Button"),
    ]
    let requests = [logged(["Delete", "dimmed", "Button"], time: 2), logged(["Save", "Button"], time: 1)]
    let speech = merge(record: record, log: reading(requests), tie: tie)
    #expect(speech.entries.map(\.seconds) == [nil, 2, 1])
  }

  @Test
  func whileTheNewestWaitsARepeatedTextGoesToTheOlderEntry() {
    let record = [VoiceOverSpokenEntry(text: "Save Button"), VoiceOverSpokenEntry(text: "Save Button")]
    let requests = [logged(["Save", "Button"], time: 1)]
    let waiting = merge(record: record, log: reading(requests), tie: .olderEntries)
    #expect(waiting.entries.map(\.fromLog) == [false, true])
    let settled = merge(record: record, log: reading(requests), tie: .newerEntries)
    #expect(settled.entries.map(\.fromLog) == [true, false])
  }

  @Test(arguments: [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries])
  func anEntryNeverTakesARequestOlderThanOneAnOlderEntryTook(_ tie: VoiceOverSpeechMerge.Tie) {
    // The log has the two texts in the other order, so only one of them can be paired.
    let record = [VoiceOverSpokenEntry(text: "Save Button"), VoiceOverSpokenEntry(text: "Delete dimmed Button")]
    let requests = [logged(["Delete", "dimmed", "Button"], time: 2), logged(["Save", "Button"], time: 1)]
    let pairs = VoiceOverSpeechMerge.pairing(record: record, items: requests.map { .request($0) }, tie: tie)
    #expect(pairs.compactMap { $0 }.count == 1)
    #expect(pairs == (tie == .olderEntries ? [nil, 0] : [1, nil]))
  }

  @Test
  func aRepeatedSequencePairsEveryEntry() {
    let record = ["Save Button", "Delete dimmed Button", "Save Button", "Delete dimmed Button"].map { VoiceOverSpokenEntry(text: $0) }
    let requests = [
      logged(["Save", "Button"], time: 4), logged(["Delete", "dimmed", "Button"], time: 3), logged(["Save", "Button"], time: 2),
      logged(["Delete", "dimmed", "Button"], time: 1),
    ]
    for tie in [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries] {
      #expect(merge(record: record, log: reading(requests), tie: tie).entries.map(\.seconds) == [4, 3, 2, 1])
    }
  }

  @Test
  func aCutEntryDoesNotTakeTheFullTextOfAnOlderAnnouncementWithTheSameStart() {
    // Two announcements whose first 64 code units are the same: VoiceOver records both as `longHint`.
    let export = ["Export", "Button", "Exports the report as a PDF file and attaches it to a new email message"]
    let calendar = ["Export", "Button", "Exports the report as a PDF file and attaches it to a calendar event"]
    let record = [VoiceOverSpokenEntry(text: longHint), VoiceOverSpokenEntry(text: longHint)]
    // The newest line has not arrived: the older request belongs to the older entry, whatever the tie.
    for tie in [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries] {
      let waiting = merge(record: record, log: reading([logged(calendar, time: 1)]), tie: tie)
      #expect(waiting.entries.map(\.fromLog) == [false, true])
      #expect(waiting.entries[0].truncationReason != nil)
      #expect(waiting.entries[1].text == calendar.joined(separator: ", "))
      // Asked for the latest entry only, the older entry still claims its request.
      let latest = merge(record: record, log: reading([logged(calendar, time: 1)]), tie: tie, limit: 1)
      #expect(latest.entries.map(\.fromLog) == [false])
      #expect(latest.entries.count == 1)
    }
    // Once the newest line arrives, each entry takes its own.
    let both = merge(record: record, log: reading([logged(export, time: 2), logged(calendar, time: 1)]), tie: .newerEntries)
    #expect(both.entries.map(\.text) == [export.joined(separator: ", "), calendar.joined(separator: ", ")])
  }

  @Test(arguments: [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries])
  func anEntryFromBeforeTheStreamNeverTakesARequestFromIt(_ tie: VoiceOverSpeechMerge.Tie) {
    // The newest entry repeats the cut text of an entry from before the stream, and only the newest was logged.
    let record = [VoiceOverSpokenEntry(text: longHint), VoiceOverSpokenEntry(text: longHint)]
    let export = ["Export", "Button", "Exports the report as a PDF file and attaches it to a new email message"]
    let speech = merge(
      record: record, log: reading([logged(export, time: 2)]), tie: tie, context: .init(preStreamStart: 1, waitedOut: false))
    #expect(speech.entries.map(\.seconds) == [2, nil])
    #expect(speech.entries[1].truncationReason == .beforeCapture)
  }

  @Test(arguments: [VoiceOverSpeechMerge.Tie.olderEntries, .newerEntries])
  func aCutEntryTakesAnItemInAnUnknownFormBeforeAnOlderEntryDoes(_ tie: VoiceOverSpeechMerge.Tie) {
    // An item in an unknown form has no text to compare, so it goes to the newest entry that can take it.
    let record = [VoiceOverSpokenEntry(text: longHint), VoiceOverSpokenEntry(text: longHint)]
    let items: [VoiceOverOutputLogItem] = [.unrecognized("SEND req:[0x1] OutputRequest: / Action: 'Alert!'")]
    #expect(VoiceOverSpeechMerge.pairing(record: record, items: items, tie: tie) == [0, nil])
  }

  @Test
  func aRequestWithNoEntryIsSkipped() {
    let speech = merge(
      record: [VoiceOverSpokenEntry(text: "Save Button")],
      log: reading([logged(["Something", "else"]), logged(["Save", "Button"])]), tie: .newerEntries)
    #expect(speech.entries.map(\.fromLog) == [true])
  }

  @Test
  func aShortEntryWithNoRequestIsWholeAndHasNoReason() {
    let speech = merge(record: [VoiceOverSpokenEntry(text: "VoiceOver on")], log: reading([]), tie: .newerEntries)
    #expect(speech.entries == [VoiceOverSpeechEntry(text: "VoiceOver on", parts: [], time: nil, truncationReason: nil)])
  }

  @Test
  func anEntryFromBeforeTheStreamWasAnnouncedBeforeCapture() {
    let speech = merge(
      record: [VoiceOverSpokenEntry(text: "Save Button"), VoiceOverSpokenEntry(text: longHint)],
      log: reading([logged(["Save", "Button"])]), tie: .newerEntries, context: .init(preStreamStart: 1, waitedOut: false))
    #expect(speech.entries.map(\.fromLog) == [true, false])
    #expect(speech.entries[1] == VoiceOverSpeechEntry(text: longHint, parts: [], time: nil, truncationReason: .beforeCapture))
  }

  @Test
  func aNewestEntryWhoseLineDidNotArriveInTheWaitIsStillArriving() {
    let record = [VoiceOverSpokenEntry(text: longHint)]
    let waited = merge(record: record, log: reading([]), tie: .newerEntries, context: .init(preStreamStart: 1, waitedOut: true))
    #expect(waited.entries.map(\.truncationReason) == [.stillArriving])
    let notWaited = merge(record: record, log: reading([]), tie: .newerEntries, context: .init(preStreamStart: 1, waitedOut: false))
    #expect(notWaited.entries.map(\.truncationReason) == [.notProvided])
  }

  @Test
  func anOlderEntryWithNoRequestWhileListeningWasNotLogged() {
    let record = [VoiceOverSpokenEntry(text: "Save Button"), VoiceOverSpokenEntry(text: longHint)]
    let speech = merge(
      record: record, log: reading([logged(["Save", "Button"])]), tie: .newerEntries, context: .init(preStreamStart: 2, waitedOut: true))
    #expect(speech.entries.map(\.truncationReason) == [nil, .notProvided])
  }

  @Test
  func anEntryPairedWithARequestInAnUnknownFormHasThatReason() {
    let speech = merge(
      record: [VoiceOverSpokenEntry(text: longHint)], log: reading(items: [.unrecognized("SEND req:[0x1] OutputRequest: / Speak: 'Save'")]),
      tie: .newerEntries, context: .init(preStreamStart: 1, waitedOut: true))
    #expect(speech.entries.map(\.truncationReason) == [.unsupportedFormat])
  }

  @Test
  func anUnrecognisedRequestDoesNotExplainAnEntryAfterIt() {
    // The unknown request is older than the Save request, so it cannot stand for the newer, unlogged entry.
    let record = [VoiceOverSpokenEntry(text: longHint), VoiceOverSpokenEntry(text: "Save Button")]
    let speech = merge(record: record, log: reading(items: [.request(logged(["Save", "Button"])), .unrecognized("odd")]), tie: .newerEntries)
    #expect(speech.entries.map(\.fromLog) == [false, true])
    #expect(speech.entries[0].truncationReason == .notProvided)
  }

  @Test
  func anUnreadableLogMakesTheFullAnnouncementUnavailable() {
    for status in [VoiceOverOutputLogReader.Status.unavailable("the log stream ended"), .notStarted] {
      let speech = merge(
        record: [VoiceOverSpokenEntry(text: longHint)], log: .init(items: [], status: status), tie: .newerEntries,
        context: .init(preStreamStart: 0, waitedOut: false))
      #expect(speech.entries.map(\.truncationReason) == [.unavailable])
    }
  }

  @Test
  func anEmptyRecordHasNoEntries() {
    #expect(merge(record: [], log: reading([logged(["Save", "Button"])]), tie: .newerEntries).entries.isEmpty)
  }

  @Test
  func theEntriesFromBeforeTheStreamAreTheOldestRunThatStartsTheRecordThen() {
    func start(_ record: [String], _ preStream: [String]) -> Int {
      VoiceOverSpeechMerge.preStreamStart(of: record, preStream: preStream)
    }
    #expect(start(["A", "B"], ["A", "B"]) == 0)
    #expect(start(["C", "A", "B"], ["A", "B"]) == 1)
    // VoiceOver dropped the oldest entry B.
    #expect(start(["D", "C", "A"], ["A", "B"]) == 2)
    #expect(start(["C", "D"], ["A", "B"]) == 2)
    #expect(start(["A"], []) == 1)
    #expect(start(["Save", "Save"], ["Save"]) == 1)
  }

  @Test
  func theTruncationReasonsAreAFixedList() {
    #expect(
      VoiceOverTruncationReason.allCases.map(\.rawValue) == [
        "before_capture", "not_provided", "still_arriving", "unsupported_format", "unavailable",
      ])
  }
}

@Suite
struct VoiceOverSpeechLimitTests {
  @Test(arguments: [0, -1])
  func aLimitBelowOneIsRejected(_ limit: Int) async {
    let simulator = SimulatorTestSupport.testableSimulator()
    await #expect {
      _ = try await simulator.voiceOverSpeech(limit: limit)
    } throws: { error in
      (error as? VoiceOverSpeechError)?.errorDescription == "the number of VoiceOver speech entries must be at least 1 (got \(limit))"
    }
  }
}

/// A `log` that runs until `end` is called, so the reader's start, delivery and restart can be watched.
private final class ScriptedLogStream: LogOperation, Sendable {
  let consumer: any DataConsumer
  private let ended = AsyncEvent<Void>()

  init(consumer: any DataConsumer) {
    self.consumer = consumer
  }

  func write(_ line: String) {
    consumer.consumeData(Data((line + "\n").utf8))
  }

  func end() {
    ended.happen(())
  }

  func waitUntilCompleted() async throws {
    try await ended.wait()
  }
}

/// A `log` that, when cancelled, writes a last line before it ends, as a process can flush output while it stops.
private final class FlushingLogStream: LogOperation, Sendable {
  let consumer: any DataConsumer
  let cancelled = AsyncEvent<Void>()

  init(consumer: any DataConsumer) {
    self.consumer = consumer
  }

  func waitUntilCompleted() async throws {
    let never = AsyncEvent<Void>()
    try await withTaskCancellationHandler {
      try await never.wait()
    } onCancel: {
      consumer.consumeData(Data((voiceOverOutputLogSample.components(separatedBy: "\n")[2] + "\n").utf8))
      consumer.consumeEndOfFile()
      cancelled.happen(())
    }
  }
}

/// A `log` that ends with `CancellationError` when `end` is called, while the task that waits for it is not cancelled.
private final class CancellationEndingLogStream: LogOperation, Sendable {
  let consumer: any DataConsumer
  private let ended = AsyncEvent<Void>()

  init(consumer: any DataConsumer) {
    self.consumer = consumer
  }

  func end() {
    ended.happen(())
  }

  func waitUntilCompleted() async throws {
    try await ended.wait()
    throw CancellationError()
  }
}

/// The streams a reader started, in order.
private actor ScriptedLog {
  private(set) var streams: [ScriptedLogStream] = []
  private(set) var arguments: [[String]] = []
  var failure: (any Error)?
  /// When set, a start waits for it to open, so a test can act while the start is in progress.
  var gate: AsyncEvent<Void>?
  /// Opens when the first start is entered, before it waits for `gate`.
  nonisolated let entered = AsyncEvent<Void>()

  func start(_ arguments: [String], _ consumer: any DataConsumer) async throws -> ScriptedLogStream {
    if !entered.hasHappened {
      entered.happen(())
    }
    if let gate {
      try await gate.wait()
    }
    if let failure {
      throw failure
    }
    let stream = ScriptedLogStream(consumer: consumer)
    streams.append(stream)
    self.arguments.append(arguments)
    return stream
  }

  func fail(with error: (any Error)?) {
    failure = error
  }

  func hold(with gate: AsyncEvent<Void>?) {
    self.gate = gate
  }
}

/// Stands in for the reader's sleep between polls: counts the rounds, and runs `onSleep` with each round's number.
private final class Sleeps: Sendable {
  private let rounds = OSAllocatedUnfairLock(initialState: 0)
  private let onSleep: @Sendable (Int) -> Void

  init(onSleep: @escaping @Sendable (Int) -> Void = { _ in }) {
    self.onSleep = onSleep
  }

  var count: Int {
    rounds.withLock { $0 }
  }

  var sleep: @Sendable (Duration) async throws -> Void {
    { [self] _ in
      let round = rounds.withLock { rounds -> Int in
        rounds += 1
        return rounds
      }
      onSleep(round)
    }
  }
}

private struct LogDidNotStart: Error, LocalizedError {
  var errorDescription: String? { "no log binary" }
}

@Suite
struct VoiceOverOutputLogReaderTests {
  private func reader(_ log: ScriptedLog, didStop: AsyncEvent<String>? = nil) -> VoiceOverOutputLogReader {
    VoiceOverOutputLogReader(
      startStream: { arguments, consumer in try await log.start(arguments, consumer) }, now: { Date(timeIntervalSince1970: 0) },
      didStop: { reason in didStop?.happen(reason) })
  }

  @Test
  func theFirstReadStartsOneStreamAndItsLinesFillTheBuffer() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    await reader.startIfNeeded()
    await reader.startIfNeeded()
    let streams = await log.streams
    #expect(streams.count == 1)
    #expect(await log.arguments == [VoiceOverOutputLog.streamArguments])
    #expect(reader.snapshot.status == .reading(since: "1970-01-01T00:00:00.000Z"))
    for line in voiceOverOutputLogSample.components(separatedBy: "\n") {
      streams[0].write(line)
    }
    #expect(reader.snapshot.requests.first?.text == "Your changes were saved to the cloud and will sync to your other devices shortly.")
  }

  @Test
  func onlyTheCallThatStartsTheStreamSaysSo() async {
    let reader = reader(ScriptedLog())
    #expect(await reader.startIfNeeded())
    #expect(await reader.startIfNeeded() == false)
  }

  private static let save = VoiceOverSpokenEntry(text: "Save Button")
  private static let delete = VoiceOverSpokenEntry(text: "Delete dimmed Button")
  private static let cut = "Export Button Exports the report as a PDF file and attaches it t"

  /// A wait of 3 rounds, short for a test.
  private static let polls = 3

  @Test
  func theCallThatStartsTheStreamDoesNotWait() async throws {
    let reader = reader(ScriptedLog())
    let sleeps = Sleeps()
    let started = await reader.startIfNeeded()
    let speech = try await reader.speech(record: [Self.save], limit: 1, startedStream: started, polls: Self.polls, sleep: sleeps.sleep)
    #expect(speech.entries.map(\.fromLog) == [false])
    #expect(sleeps.count == 0)
  }
  @Test
  func aRepeatCallWithNoNewSpeechDoesNotWait() async throws {
    let reader = reader(ScriptedLog())
    let sleeps = Sleeps()
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls, sleep: sleeps.sleep)
    let speech = try await reader.speech(
      record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls, sleep: sleeps.sleep)
    #expect(speech.entries.map(\.fromLog) == [false])
    #expect(sleeps.count == 0)
  }
  @Test
  func newSpeechWaitsForItsLine() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    let stream = try #require(await log.streams.first)
    // The line arrives during the first round of the wait.
    let sleeps = Sleeps { round in
      if round == 1 {
        stream.write(voiceOverOutputLogSample.components(separatedBy: "\n")[3])
      }
    }
    let speech = try await reader.speech(
      record: [Self.delete, Self.save], limit: 2, startedStream: await reader.startIfNeeded(), polls: Self.polls, sleep: sleeps.sleep)
    #expect(speech.entries.map(\.fromLog) == [true, false])
    #expect(speech.entries.first?.text == "Delete, dimmed, Button")
    #expect(sleeps.count == 1, "the wait ends at the next poll after the line")
  }
  @Test
  func newSpeechWithNoLineWaitsOnceThenNoMore() async throws {
    let reader = reader(ScriptedLog())
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    let first = Sleeps()
    _ = try await reader.speech(record: [Self.delete, Self.save], limit: 1, startedStream: false, polls: Self.polls, sleep: first.sleep)
    #expect(first.count == Self.polls)
    let again = Sleeps()
    let speech = try await reader.speech(record: [Self.delete, Self.save], limit: 1, startedStream: false, polls: Self.polls, sleep: again.sleep)
    #expect(speech.entries.map(\.fromLog) == [false])
    #expect(again.count == 0)
  }
  @Test
  func newSpeechWhoseLineIsInAnUnknownFormDoesNotWait() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    let stream = try #require(await log.streams.first)
    stream.write(
      #"{"timestamp":"2026-12-09 15:29:58.321819+0000","eventMessage":"SEND req:[0x1] OutputRequest:\nAction: 'Alert!'\nInterrupts everything","formatString":"SEND req:%@","processID":95382}"#
    )
    #expect(reader.snapshot.items.count == 1)
    let sleeps = Sleeps()
    let speech = try await reader.speech(
      record: [VoiceOverSpokenEntry(text: "Alert!"), Self.save], limit: 1, startedStream: false, polls: Self.polls, sleep: sleeps.sleep)
    #expect(speech.entries.map(\.fromLog) == [false])
    #expect(sleeps.count == 0)
  }
  @Test
  func aNewestEntryThatRepeatsAPreStreamTextTakesItsLineWithoutWaiting() async throws {
    // Record [Save (new), Save (before the stream)] with one Save line: the entry from before the stream cannot take a
    // line of this stream, so the line is the newest entry's at once, and no call waits.
    let log = ScriptedLog()
    let reader = reader(log)
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    let stream = try #require(await log.streams.first)
    stream.write(voiceOverOutputLogSample.components(separatedBy: "\n")[2])
    #expect(reader.snapshot.requests.count == 1)
    let record = [Self.save, Self.save]
    let sleeps = Sleeps()
    let first = try await reader.speech(record: record, limit: 2, startedStream: false, polls: Self.polls, sleep: sleeps.sleep)
    #expect(first.entries.map(\.fromLog) == [true, false])
    #expect(first.entries[1].truncationReason == nil, "a short entry is whole")
    let again = try await reader.speech(record: record, limit: 2, startedStream: false, polls: Self.polls, sleep: sleeps.sleep)
    #expect(again.entries.map(\.fromLog) == [true, false])
    #expect(sleeps.count == 0)
  }
  @Test
  func releasingAReaderWhoseStreamFlushesALineOnCancellationFinishes() async throws {
    let streams = OSAllocatedUnfairLock<[FlushingLogStream]>(initialState: [])
    var reader: VoiceOverOutputLogReader? = VoiceOverOutputLogReader(startStream: { _, consumer in
      let stream = FlushingLogStream(consumer: consumer)
      streams.withLock { $0.append(stream) }
      return stream
    })
    await reader?.startIfNeeded()
    let stream = try #require(streams.withLock { $0.first })
    reader = nil
    try await stream.cancelled.wait()
    #expect(stream.cancelled.hasHappened)
  }

  @Test
  func aStreamThatEndsWithACancellationErrorIsReportedAndStartedAgain() async throws {
    let streams = OSAllocatedUnfairLock<[CancellationEndingLogStream]>(initialState: [])
    let didStop = AsyncEvent<String>()
    let reader = VoiceOverOutputLogReader(
      startStream: { _, consumer in
        let stream = CancellationEndingLogStream(consumer: consumer)
        streams.withLock { $0.append(stream) }
        return stream
      }, now: { Date(timeIntervalSince1970: 0) }, didStop: { didStop.happen($0) })
    #expect(await reader.startIfNeeded())
    let first = try #require(streams.withLock { $0.first })
    first.end()
    let reason = try await didStop.wait()
    #expect(reason.hasPrefix("the log stream ended: "))
    #expect(reader.snapshot.status == .unavailable(reason))
    #expect(await reader.startIfNeeded())
    #expect(streams.withLock { $0.count } == 2)
    #expect(reader.snapshot.status == .reading(since: "1970-01-01T00:00:00.000Z"))
  }
  @Test
  func aStreamThatEndsIsStartedAgainEmpty() async throws {
    let log = ScriptedLog()
    let didStop = AsyncEvent<String>()
    let reader = reader(log, didStop: didStop)
    await reader.startIfNeeded()
    let first = try #require(await log.streams.first)
    first.write(voiceOverOutputLogSample.components(separatedBy: "\n")[1])
    #expect(reader.snapshot.requests.count == 1)
    first.end()
    #expect(try await didStop.wait() == "the log stream ended")
    #expect(reader.snapshot.status == .unavailable("the log stream ended"))
    await reader.startIfNeeded()
    #expect(await log.streams.count == 2)
    #expect(reader.snapshot.requests.isEmpty)
    // A late line from the old stream is not taken: lines are handled as they are written.
    first.write(voiceOverOutputLogSample.components(separatedBy: "\n")[2])
    #expect(reader.snapshot.requests.isEmpty)
  }
  @Test
  func aStreamThatCannotStartIsReportedAndTriedAgain() async throws {
    let log = ScriptedLog()
    await log.fail(with: LogDidNotStart())
    let reader = reader(log)
    await reader.startIfNeeded()
    #expect(reader.snapshot.status == .unavailable("`log stream` did not start: no log binary"))
    await log.fail(with: nil)
    await reader.startIfNeeded()
    #expect(await log.streams.count == 1)
    #expect(reader.snapshot.status == .reading(since: "1970-01-01T00:00:00.000Z"))
  }

  @Test
  func aStartThatFailsWhileAnotherCallWaitsReportsTheFailureToBoth() async throws {
    let log = ScriptedLog()
    let gate = AsyncEvent<Void>()
    await log.hold(with: gate)
    await log.fail(with: LogDidNotStart())
    let reader = reader(log)
    async let first = reader.startIfNeeded()
    async let second = reader.startIfNeeded()
    try await log.entered.wait()
    gate.happen(())
    #expect(await [first, second] == [true, true])
    // Both calls return only after the failure is in the status.
    #expect(reader.snapshot.status == .unavailable("`log stream` did not start: no log binary"))
  }
  @Test
  func aCallDuringAStartReturnsOnlyOnceTheStreamRuns() async throws {
    let log = ScriptedLog()
    let gate = AsyncEvent<Void>()
    await log.hold(with: gate)
    let reader = reader(log)
    let first = Task { await reader.startIfNeeded() }
    try await log.entered.wait()
    let second = Task {
      _ = await reader.startIfNeeded()
      // Whether it joined the start or came after it, it returns once the stream runs.
      return reader.snapshot.status
    }
    #expect(await log.streams.isEmpty)
    gate.happen(())
    #expect(await first.value)
    #expect(await second.value == .reading(since: "1970-01-01T00:00:00.000Z"))
    #expect(await log.streams.count == 1)
  }
  @Test
  func aVoiceOverRestartForgetsTheLastRecordAndWhatCameBeforeTheStream() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    let record = [VoiceOverSpokenEntry(text: Self.cut), VoiceOverSpokenEntry(text: "VoiceOver on")]
    let first = try await reader.speech(record: record, limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    #expect(first.entries.map(\.truncationReason) == [.beforeCapture])
    let stream = try #require(await log.streams.first)
    let line = voiceOverOutputLogSample.components(separatedBy: "\n")[1]
    stream.write(line)
    stream.write(line.replacingOccurrences(of: "95382", with: "95383"))
    #expect(reader.snapshot.requests.first?.processIdentifier == 95383)
    let sleeps = Sleeps()
    let again = try await reader.speech(record: record, limit: 1, startedStream: false, polls: Self.polls, sleep: sleeps.sleep)
    #expect(sleeps.count == Self.polls)
    #expect(again.entries.map(\.truncationReason) == [.stillArriving])
  }
  @Test
  func aStreamStartedBeforeVoiceOverListensFromTheStart() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    await reader.startIfNeeded(beforeVoiceOver: true)
    #expect(await log.streams.count == 1)
    // VoiceOver's start-up announcement alone: VoiceOver does not log it, so it does not wait.
    let quick = Sleeps()
    let announcement = try await reader.speech(
      record: [VoiceOverSpokenEntry(text: Self.cut)], limit: 1, startedStream: false, polls: Self.polls, sleep: quick.sleep)
    #expect(announcement.entries.map(\.truncationReason) == [.notProvided])
    #expect(quick.count == 0)
    // Nothing in the record came before the stream, so a newer entry waits for its line.
    let waited = Sleeps()
    let newer = try await reader.speech(
      record: [VoiceOverSpokenEntry(text: Self.cut), VoiceOverSpokenEntry(text: Self.cut)], limit: 2, startedStream: false, polls: Self.polls,
      sleep: waited.sleep)
    #expect(newer.entries.map(\.truncationReason) == [.stillArriving, .notProvided])
    #expect(waited.count == Self.polls)
  }
  @Test
  func aStartWhileVoiceOverIsOnLearnsWhatCameBeforeTheStreamOnTheFirstRead() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    await reader.startIfNeeded(beforeVoiceOver: false)
    let record = [VoiceOverSpokenEntry(text: Self.cut)]
    let speech = try await reader.speech(record: record, limit: 1, startedStream: false, polls: Self.polls)
    #expect(speech.entries.map(\.truncationReason) == [.beforeCapture])
  }

  @Test
  func aNewEntryWithNoLineIsStillArrivingThenNotInTheLog() async throws {
    let reader = reader(ScriptedLog())
    _ = try await reader.speech(record: [Self.save], limit: 1, startedStream: await reader.startIfNeeded(), polls: Self.polls)
    let record = [VoiceOverSpokenEntry(text: Self.cut), Self.save]
    let first = try await reader.speech(record: record, limit: 1, startedStream: false, polls: Self.polls)
    #expect(first.entries.map(\.truncationReason) == [.stillArriving])
    let again = try await reader.speech(record: record, limit: 1, startedStream: false, polls: Self.polls)
    #expect(again.entries.map(\.truncationReason) == [.notProvided])
  }

  @Test
  func aStartBeforeVoiceOverOnAReadingStreamForgetsTheEarlierVoiceOversRequests() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    await reader.startIfNeeded()
    let stream = try #require(await log.streams.first)
    stream.write(voiceOverOutputLogSample.components(separatedBy: "\n")[2])
    await reader.startIfNeeded(beforeVoiceOver: true)
    #expect(await log.streams.count == 1, "the running stream is kept")
    #expect(reader.snapshot.items.isEmpty)
    let speech = try await reader.speech(record: [Self.save], limit: 1, startedStream: false, polls: Self.polls)
    #expect(speech.entries.map(\.fromLog) == [false], "the earlier VoiceOver's Save request is not the new entry's")
  }

  @Test
  func aStopSaysVoiceOverIsOffUntilTheNextStart() async {
    let reader = reader(ScriptedLog())
    #expect(reader.stopState.stoppedSinceStart == false)
    await reader.startIfNeeded()
    reader.stop()
    #expect(reader.stopState.stoppedSinceStart)
    await reader.startIfNeeded(beforeVoiceOver: true)
    #expect(reader.stopState.stoppedSinceStart == false)
  }

  @Test
  func aStartAskedForBeforeAStopDoesNotRunAfterIt() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    let stops = reader.stopState.stops
    reader.stop()
    #expect(await reader.startIfNeeded(beforeVoiceOver: true, unlessStoppedSince: stops) == false)
    #expect(await log.streams.isEmpty)
    #expect(reader.snapshot.status == .notStarted)
    // A start asked for after the stop runs.
    #expect(await reader.startIfNeeded(beforeVoiceOver: true, unlessStoppedSince: reader.stopState.stops))
    #expect(await log.streams.count == 1)
  }

  @Test
  func stoppingEndsTheStreamAndTheNextStartBeginsAgain() async throws {
    let log = ScriptedLog()
    let reader = reader(log)
    await reader.startIfNeeded(beforeVoiceOver: true)
    let first = try #require(await log.streams.first)
    first.write(voiceOverOutputLogSample.components(separatedBy: "\n")[1])
    reader.stop()
    #expect(reader.snapshot == .init(items: [], status: .notStarted))
    // A late line from the stopped stream is not taken: lines are handled as they are written.
    first.write(voiceOverOutputLogSample.components(separatedBy: "\n")[2])
    #expect(reader.snapshot.requests.isEmpty)
    #expect(await reader.startIfNeeded())
    #expect(await log.streams.count == 2)
    // The new start could not tell what came before it, so the first read learns it.
    let speech = try await reader.speech(record: [VoiceOverSpokenEntry(text: Self.cut)], limit: 1, startedStream: true, polls: Self.polls)
    #expect(speech.entries.map(\.truncationReason) == [.beforeCapture])
  }
}
