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
import os

// Nested in `AccessibilityClientProviderTests`: both suites replace `FBAXClientProvider`'s process-wide runtime,
// and that suite's serialization, which nested suites inherit, keeps them from running at the same time.
extension AccessibilityClientProviderTests {
  /// `voiceover-focus` answers as `hittest` does, from the element VoiceOver names rather than one under a point.
  @Suite
  struct AccessibilityVoiceOverFocusTests {
    private let request: [String: Any] = ["verb": "voiceover-focus"]

    private func withRuntime(_ body: (FBAXFakeRuntime) throws -> Void) rethrows {
      let runtime = FBAXFakeRuntime()
      FBAXClientProvider.setRuntimeForTesting(runtime)
      defer { FBAXClientProvider.setRuntimeForTesting(nil) }
      try body(runtime)
    }

    @Test
    func theCursorElementIsReadWithItsOwningPid() throws {
      try withRuntime { runtime in
        let cell = FBAXFakeElement.readable("SwiftUI.AccessibilityNode")
        cell.attributes = [
          "XC_kAXXCAttributeElementType": "SwiftUI.AccessibilityNode",
          "XC_kAXXCAttributeLabel": "General",
        ]
        runtime.voiceOverFocusOutcome = .hit(cell, owningProcessIdentifier: 4321)

        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == true)
        #expect(response["pid"] as? Int == 4321)
        let tree = try #require(response["tree"] as? NSDictionary)
        #expect(tree["XC_kAXXCAttributeLabel"] as? String == "General")
        #expect(runtime.operations.firstObject as? String == "voiceOverFocus")
        #expect(runtime.hitTestCount == 0)
      }
    }

    @Test
    func noCursorElementIsAnEmptyAnswer() {
      withRuntime { runtime in
        runtime.voiceOverFocusOutcome = .empty()
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == true)
        #expect(response["empty"] as? Bool == true)
        #expect(response["tree"] == nil)
      }
    }

    @Test
    func voiceOverBeingOffIsARuntimeFailureNamingIt() {
      withRuntime { runtime in
        runtime.voiceOverFocusOutcome = .failed("VoiceOver is off")
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
        #expect(response["error"] as? String == "VoiceOver is off")
        #expect(response["error_kind"] as? String == "runtime_failed")
      }
    }

    @Test
    func aCursorElementThatCannotBeReadNamesTheCursorElement() {
      withRuntime { runtime in
        runtime.voiceOverFocusOutcome = .hit(FBAXFakeElement.applicationNotResponding(), owningProcessIdentifier: 4321)
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["error_kind"] as? String == "application_not_responding")
        #expect(response["error"] as? String == "pid 4321 did not respond to the read of the VoiceOver cursor element before it timed out")
      }
    }

    @Test
    func anExceptionStaysInsideTheRuntimeBoundary() {
      withRuntime { runtime in
        runtime.raiseOnOperation = "voiceOverFocus"
        let response = AccessibilityService.handleRequest(request) as NSDictionary
        #expect(response["ok"] as? Bool == false)
      }
    }
  }
}

/// What a VoiceOver answer of "no cursor element" means, given what could be observed about the bridge and VoiceOver.
@Suite
struct VoiceOverNoCursorTests {
  @Test
  func anEntitledBridgeAndARunningVoiceOverMeanTheCursorIsOnNothing() {
    #expect(FBAXVoiceOverNoCursorFailure(.granted, .running) == nil)
  }

  @Test
  func aMissingEntitlementIsNamed() throws {
    let failure = try #require(FBAXVoiceOverNoCursorFailure(.absent, .running))
    #expect(failure.contains("com.apple.accessibility.api"))
  }

  @Test
  func unreadableEntitlementsAreNotAnAnswer() {
    #expect(FBAXVoiceOverNoCursorFailure(.unknown, .running) != nil)
  }

  @Test
  func aVoiceOverNotRunningYetIsNamed() throws {
    let failure = try #require(FBAXVoiceOverNoCursorFailure(.granted, .gone))
    #expect(failure.contains("not running yet"))
  }

  @Test
  func anUnreadableProcessTableIsNotAnAnswer() {
    #expect(FBAXVoiceOverNoCursorFailure(.granted, .unknown) != nil)
  }
}

/// The clock the VoiceOver reply wait reads; C function pointers capture nothing, so it is global and the suite
/// is serialized for it.
private let voiceOverClock = OSAllocatedUnfairLock(initialState: (now: 0.0, sleeps: 0))

private let voiceOverNow: @convention(c) () -> Double = { voiceOverClock.withLock { $0.now } }
private let voiceOverSleep: @convention(c) (Double) -> Void = { seconds in
  voiceOverClock.withLock {
    $0.now += seconds
    $0.sleeps += 1
  }
}

/// How a read of VoiceOver's cursor tells VoiceOver not replying from VoiceOver naming nothing.
@Suite(.serialized)
struct VoiceOverReplyWaitTests {
  private var wait: FBAXVoiceOverReplyWait {
    FBAXVoiceOverReplyWait(noReplySeconds: 0.75, waitSeconds: 4, interval: 0.25, now: voiceOverNow, sleep: voiceOverSleep)
  }

  /// Reads in turn: each answer, after taking `seconds` on the fake clock.
  private func read(_ replies: [(answer: Any?, seconds: Double)]) -> (answer: Any?, answered: Bool, reads: Int, sleeps: Int) {
    voiceOverClock.withLock { $0 = (now: 0, sleeps: 0) }
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let reply = FBAXReadVoiceOverCursor(
      {
        let index = reads.withLock { count -> Int in
          count += 1
          return count - 1
        }
        let reply = replies[min(index, replies.count - 1)]
        let seconds = reply.seconds
        voiceOverClock.withLock { $0.now += seconds }
        return reply.answer
      }, wait)
    return (reply.element, reply.answered, reads.withLock { $0 }, voiceOverClock.withLock { $0.sleeps })
  }

  @Test
  func anElementIsReturnedAtOnce() {
    let result = read([(Data([1]), 0.002)])
    #expect(result.answer as? Data == Data([1]))
    #expect(result.answered)
    #expect(result.reads == 1)
  }

  @Test
  func aQuickNilIsVoiceOverNamingNothing() {
    let result = read([(nil, 0.002)])
    #expect(result.answer == nil)
    #expect(result.answered)
    #expect(result.reads == 1)
    #expect(result.sleeps == 0)
  }

  @Test
  func aNilAfterTheNoReplyTimeIsAskedAgainUntilVoiceOverAnswers() {
    let result = read([(nil, 1.0), (nil, 1.0), (Data([2]), 0.1)])
    #expect(result.answer as? Data == Data([2]))
    #expect(result.answered)
    #expect(result.reads == 3)
  }

  @Test
  func aVoiceOverThatNeverRepliesIsNotAnAnswer() {
    let result = read([(nil, 1.0)])
    #expect(result.answer == nil)
    #expect(!result.answered)
    #expect(voiceOverClock.withLock { $0.now } >= 4)
  }

  @Test
  func theDefaultSeparatesTheRepliesSeenFromTheirAbsence() {
    #expect(FBAXVoiceOverReplyDefaultWait.noReplySeconds > 0.45)
    #expect(FBAXVoiceOverReplyDefaultWait.noReplySeconds < 1.0)
    #expect(FBAXVoiceOverReplyDefaultWait.waitSeconds > 1.5)
  }
}
