/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
import SimulatorFrameworkBridgeRuntime
import SimulatorFrameworkBridgeSupport
import Testing

// Nested in `AccessibilityClientProviderTests`: both suites replace `FBAXClientProvider`'s process-wide runtime,
// and that suite's serialization, which nested suites inherit, keeps them from running at the same time.
extension AccessibilityClientProviderTests {
  /// `voiceover-speech` answers with VoiceOver's spoken record as the runtime reads it.
  @Suite
  struct AccessibilityVoiceOverSpeechTests {
    private let request: [String: Any] = ["verb": "voiceover-speech"]

    private func withRuntime(_ body: (FBAXFakeRuntime) throws -> Void) rethrows {
      let runtime = FBAXFakeRuntime()
      FBAXClientProvider.setRuntimeForTesting(runtime)
      defer { FBAXClientProvider.setRuntimeForTesting(nil) }
      try body(runtime)
    }

    @Test
    func theRecordIsAnsweredNewestFirst() throws {
      try withRuntime { runtime in
        runtime.voiceOverSpeechOutcome = .recorded([
          FBAXSpokenEntry(text: "Delete dimmed Button"),
          FBAXSpokenEntry(text: "Save Button"),
        ])
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == true)
        let entries = try #require(response["entries"] as? [[String: Any]])
        #expect(entries.map { $0["text"] as? String } == ["Delete dimmed Button", "Save Button"])
        #expect(entries.allSatisfy { $0.keys.sorted() == ["text"] })
        #expect(runtime.operations.firstObject as? String == "voiceOverSpeech")
      }
    }

    @Test
    func anEmptyRecordIsAnAnswer() throws {
      try withRuntime { runtime in
        runtime.voiceOverSpeechOutcome = .recorded([])
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == true)
        let entries = try #require(response["entries"] as? [Any])
        #expect(entries.isEmpty)
      }
    }

    @Test
    func voiceOverBeingOffHasItsOwnKind() {
      withRuntime { runtime in
        runtime.voiceOverSpeechOutcome = .voiceOverOff()
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
        #expect(response["error"] as? String == "VoiceOver is off")
        #expect(response["error_kind"] as? String == "voiceover_off")
      }
    }

    @Test
    func voiceOverNotAnsweringHasItsOwnKind() {
      withRuntime { runtime in
        runtime.voiceOverSpeechOutcome = .voiceOverNotAnswering("VoiceOver did not answer within 4 s; it may still be starting")
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
        #expect(response["error"] as? String == "VoiceOver did not answer within 4 s; it may still be starting")
        #expect(response["error_kind"] as? String == "voiceover_not_answering")
      }
    }

    @Test
    func anotherFailureIsARuntimeFailureNamingIt() {
      withRuntime { runtime in
        runtime.voiceOverSpeechOutcome = .failed("AXVoiceOverServer is unavailable")
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
        #expect(response["error"] as? String == "AXVoiceOverServer is unavailable")
        #expect(response["error_kind"] as? String == "runtime_failed")
      }
    }

    @Test
    func anExceptionStaysInsideTheRuntimeBoundary() {
      withRuntime { runtime in
        runtime.raiseOnOperation = "voiceOverSpeech"
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
      }
    }
  }
}

/// How VoiceOver's answer to `lastSpokenContents` is read as a record.
@Suite
struct VoiceOverSpokenRecordTests {
  @Test
  func eachEntryKeepsItsText() {
    let outcome = FBAXSpeechOutcomeFromRecord([
      ["combinedActionString": "Account settings Heading", "combinedOriginalString": "Account settings Heading"],
      ["combinedActionString": "VoiceOver on"],
    ])
    #expect(outcome.status == .recorded)
    #expect(outcome.entries.map(\.text) == ["Account settings Heading", "VoiceOver on"])
  }

  @Test
  func anEmptyListIsAnEmptyRecord() {
    let outcome = FBAXSpeechOutcomeFromRecord([Any]())
    #expect(outcome.status == .recorded)
    #expect(outcome.entries.isEmpty)
  }

  @Test
  func anAnswerThatIsNotAListIsNotARecord() throws {
    let outcome = FBAXSpeechOutcomeFromRecord(["combinedActionString": "Save Button"])
    #expect(outcome.status == .failed)
    #expect(try #require(outcome.failureReason).contains("not a list"))
  }

  @Test
  func anEntryIsReadByItsTextAlone() {
    let outcome = FBAXSpeechOutcomeFromRecord([["combinedActionString": "Save Button", "finishedSuccessfully": false]])
    #expect(outcome.status == .recorded)
    #expect(outcome.entries.map(\.text) == ["Save Button"])
  }

  @Test
  func anOutputWithoutTextSpokeNothingAndIsLeftOut() {
    let outcome = FBAXSpeechOutcomeFromRecord([
      [:],
      ["combinedActionString": "Fitness Double-tap to open."],
    ])
    #expect(outcome.status == .recorded)
    #expect(outcome.entries.map(\.text) == ["Fitness Double-tap to open."])
  }

  @Test
  func textThatIsNotAStringIsNotARecord() {
    let outcome = FBAXSpeechOutcomeFromRecord([["combinedActionString": 7]])
    #expect(outcome.status == .failed)
  }
}
