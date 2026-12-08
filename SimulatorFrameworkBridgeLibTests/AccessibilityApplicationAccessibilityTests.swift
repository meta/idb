/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
import Testing
import os

/// Stands in for libAccessibility and the clock: the stored preference, this process's cached copy of it (which
/// the process's own writes update and other processes' clears do not), the technology and its processes.
private struct FakeAccessibility {
  var now = 0.0
  var sleeps = 0
  var applicationAccessibility = false
  var cached = false
  var technologyOn = true
  var technologyWrites: [Bool] = []
  /// Times a write turned the stored preference from off back to on.
  var restores = 0
  var turnedOffAt: Double?
  /// Whether the off write itself clears application accessibility.
  var writeClears = true
  /// Seconds after the off write at which the technology's processes exit, clearing application accessibility
  /// once more; `nil` for processes that do not exit while it is watched.
  var exitsAfter: Double? = 1
  var exitCleared = false
  /// Seconds after the off write at which the technology's process is first running: 0 for one already
  /// running, `nil` for one that never starts while it is watched.
  var startsAfter: Double? = 0
  /// Whether the process table cannot be read.
  var presenceUnknown = false
  /// Whether turning application accessibility back on takes effect.
  var restoreTakes = true

  var exited: Bool {
    guard let turnedOffAt, let exitsAfter else { return false }
    return now - turnedOffAt >= exitsAfter
  }

  mutating func advance() {
    guard exited, !exitCleared else { return }
    exitCleared = true
    applicationAccessibility = false
  }
}

/// The entry points are C function pointers, which capture nothing, so the state they act on is global; the
/// suite is serialized for it.
private let fake = OSAllocatedUnfairLock(initialState: FakeAccessibility())

private let writeTechnology: @convention(c) (Bool) -> Void = { enabled in
  fake.withLock { state in
    state.technologyWrites.append(enabled)
    if enabled {
      state.technologyOn = true
      state.applicationAccessibility = true
      state.cached = true
      return
    }
    guard state.technologyOn else { return }
    state.technologyOn = false
    state.turnedOffAt = state.now
    if state.writeClears {
      state.applicationAccessibility = false
      state.cached = false
    }
  }
}
private let technologyEnabled: @convention(c) () -> Bool = { fake.withLock { $0.technologyOn } }
private let technologyPresence: @convention(c) () -> FBAXProcessPresence = {
  fake.withLock { state in
    state.advance()
    if state.presenceUnknown { return .unknown }
    guard let turnedOffAt = state.turnedOffAt else { return .running }
    guard let startsAfter = state.startsAfter, state.now - turnedOffAt >= startsAfter else { return .gone }
    return state.exited ? .gone : .running
  }
}
private let readStoredApplicationAccessibility: @convention(c) () -> Bool = {
  fake.withLock { state in
    state.advance()
    return state.applicationAccessibility
  }
}
private let writeApplicationAccessibility: @convention(c) (Bool) -> Void = { enabled in
  fake.withLock { state in
    // Like libAccessibility's setter, a write the cached value says is already made is skipped.
    guard enabled != state.cached else { return }
    state.cached = enabled
    guard state.restoreTakes else { return }
    if enabled && !state.applicationAccessibility {
      state.restores += 1
    }
    state.applicationAccessibility = enabled
  }
}
private let fakeNow: @convention(c) () -> Double = { fake.withLock { $0.now } }
private let fakeSleep: @convention(c) (Double) -> Void = { seconds in
  fake.withLock { state in
    state.sleeps += 1
    state.now += seconds
  }
}

/// The production bounds, on the fake clock.
private let watch = FBAXApplicationAccessibilityWatch(
  seconds: FBAXApplicationAccessibilityDefaultWatch.seconds,
  stable: FBAXApplicationAccessibilityDefaultWatch.stable,
  interval: FBAXApplicationAccessibilityDefaultWatch.interval,
  now: fakeNow,
  sleep: fakeSleep)

private let functions = FBAXAssistiveTechnologyFunctions(
  technologyEnabled: technologyEnabled,
  technologyPresence: technologyPresence,
  storedApplicationAccessibilityEnabled: readStoredApplicationAccessibility,
  setApplicationAccessibilityEnabled: writeApplicationAccessibility)

@Suite(.serialized)
struct AccessibilityApplicationAccessibilityTests {
  private func reset(
    applicationAccessibilityOn: Bool = true, technologyOn: Bool = true, writeClears: Bool = true, exitsAfter: Double? = 1,
    startsAfter: Double? = 0, presenceUnknown: Bool = false, restoreTakes: Bool = true
  ) {
    fake.withLock {
      $0 = FakeAccessibility(
        applicationAccessibility: applicationAccessibilityOn, cached: applicationAccessibilityOn, technologyOn: technologyOn,
        writeClears: writeClears, exitsAfter: exitsAfter, restoreTakes: restoreTakes)
      $0.startsAfter = startsAfter
      $0.presenceUnknown = presenceUnknown
    }
  }

  private var state: FakeAccessibility { fake.withLock { $0 } }

  private func write(_ enabled: Bool, _ functions: FBAXAssistiveTechnologyFunctions = functions) -> Bool {
    FBAXSetAssistiveTechnologyKeepingApplicationAccessibility(writeTechnology, enabled, functions, watch)
  }

  @Test
  func turningATechnologyOffRestoresApplicationAccessibilityItCleared() {
    reset(exitsAfter: 0)
    #expect(write(false))
    #expect(state.technologyWrites == [false])
    #expect(state.applicationAccessibility)
    #expect(state.restores == 1)
  }

  @Test
  func theWaitEndsOnceTheProcessesAreGoneAndTwoReadsFindItOn() {
    reset(exitsAfter: 1)
    #expect(write(false))
    #expect(state.applicationAccessibility)
    #expect(state.restores == 2, "the write's clear and the exit's")
    #expect(state.now >= 1 + watch.stable)
    #expect(state.now < 1 + watch.stable + 2 * watch.interval, "returns as soon as the second stable read is due")
  }

  @Test
  func theClearWhenTheProcessesExitIsRestoredEvenThoughTheCacheSaysOn() {
    reset(writeClears: false, exitsAfter: 1)
    #expect(write(false))
    #expect(state.applicationAccessibility)
    #expect(state.restores == 1)
  }

  @Test
  func aLateExitIsWaitedFor() {
    // VoiceOver turned off while still starting: its processes exit about 4.5 s after the write.
    reset(exitsAfter: 4.5)
    #expect(write(false))
    #expect(state.applicationAccessibility)
    #expect(state.restores == 2)
    #expect(state.now >= 4.5 + watch.stable)
  }

  @Test
  func processesThatOutliveTheWaitEndItAtTheBound() {
    reset(exitsAfter: nil)
    #expect(write(false))
    #expect(state.now >= watch.seconds)
    #expect(state.now < watch.seconds + 2 * watch.interval)
  }

  @Test
  func withoutAProcessCheckTheWaitLastsTheBound() {
    reset(exitsAfter: 1)
    var unchecked = functions
    unchecked.technologyPresence = nil
    #expect(write(false, unchecked))
    #expect(state.applicationAccessibility)
    #expect(state.now >= watch.seconds)
  }

  @Test
  func aProcessNeverSeenRunningKeepsTheWaitGoingToTheBound() {
    // Disabled straight after enabling, before the process started: its exit, and the clear with it, may come later.
    reset(exitsAfter: nil, startsAfter: nil)
    #expect(write(false))
    #expect(state.now >= watch.seconds)
  }

  @Test
  func aProcessThatStartsAfterTheWriteIsWaitedForUntilItExits() {
    reset(exitsAfter: 4, startsAfter: 0.3)
    #expect(write(false))
    #expect(state.applicationAccessibility)
    #expect(state.restores == 2)
    #expect(state.now >= 4 + watch.stable)
    #expect(state.now < watch.seconds)
  }

  @Test
  func aProcessTableThatCannotBeReadKeepsTheWaitGoingToTheBound() {
    reset(exitsAfter: 0.5, presenceUnknown: true)
    #expect(write(false))
    #expect(state.applicationAccessibility)
    #expect(state.now >= watch.seconds)
  }

  @Test
  func turningOffATechnologyThatWasAlreadyOffWritesNothingAndDoesNotWait() {
    reset(technologyOn: false)
    #expect(write(false))
    #expect(state.technologyWrites == [], "the write alone would make libAccessibility recompute application accessibility")
    #expect(state.sleeps == 0)
    #expect(state.applicationAccessibility)
    #expect(state.restores == 0)
  }

  @Test
  func applicationAccessibilityThatCannotBeTurnedBackOnIsReported() {
    reset(restoreTakes: false)
    #expect(!write(false))
    #expect(!state.applicationAccessibility)
    #expect(state.restores == 0)
  }

  @Test
  func applicationAccessibilityThatWasOffStaysOffWithoutWaiting() {
    reset(applicationAccessibilityOn: false)
    #expect(write(false))
    #expect(!state.applicationAccessibility)
    #expect(state.restores == 0)
    #expect(state.sleeps == 0)
  }

  @Test
  func turningATechnologyOnIsNotWatched() {
    reset(technologyOn: false)
    #expect(write(true))
    #expect(state.technologyWrites == [true])
    #expect(state.restores == 0)
    #expect(state.sleeps == 0)
  }

  @Test
  func withoutTheApplicationAccessibilityEntryPointsOnlyTheWriteHappens() {
    reset()
    var noRead = functions
    noRead.storedApplicationAccessibilityEnabled = nil
    var noSet = functions
    noSet.setApplicationAccessibilityEnabled = nil
    #expect(write(false, noRead))
    reset()
    #expect(write(false, noSet))
    #expect(state.technologyWrites == [false])
    #expect(state.restores == 0)
    #expect(state.sleeps == 0)
  }

  @Test
  func aStoredPreferenceIsReadFromThePreferencesStore() {
    // A stand-in key: the real ones would change what this simulator's accessibility does.
    let key = "IDBStoredPreferenceProbe"
    let domain = "com.apple.Accessibility" as CFString
    func store(_ value: CFPropertyList?) {
      CFPreferencesSetAppValue(key as CFString, value, domain)
      CFPreferencesAppSynchronize(domain)
    }
    defer { store(nil) }
    store(nil)
    #expect(!FBAXStoredAccessibilityPreference(key), "unset reads as off")
    store(kCFBooleanTrue)
    #expect(FBAXStoredAccessibilityPreference(key))
    store(0 as NSNumber)
    #expect(!FBAXStoredAccessibilityPreference(key), "a number is read as its truth value")
    store("yes" as NSString)
    #expect(!FBAXStoredAccessibilityPreference(key), "neither a boolean nor a number reads as off")
  }

  @Test
  func noProcessOfThisNameIsRunningInThisSimulator() {
    #expect(FBAXSimulatorProcessPresence("idb-no-such-process") == .gone)
  }
}
