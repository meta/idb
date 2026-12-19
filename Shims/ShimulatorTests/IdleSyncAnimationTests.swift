/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import ShimulatorIdleSyncCore
import Testing

/// An animation added with the given values and every other one Core Animation's default.
private func timing(
  duration: Double, repeatCount: Double = 0, repeatDuration: Double = 0, autoreverses: Bool = false,
  speed: Double = 1, beginTime: Double = 0, beginTimeIsRelative: Bool = false, beginTimeModeKnown: Bool = true,
  layerTime: Double = 0, layerSpeed: Double = 1, transactionDuration: Double = 0.25
) -> IdleSyncAnimation {
  IdleSyncAnimation(
    duration: duration, repeatCount: repeatCount, repeatDuration: repeatDuration, autoreverses: autoreverses,
    speed: speed, beginTime: beginTime, beginTimeIsRelative: beginTimeIsRelative,
    beginTimeModeKnown: beginTimeModeKnown, layerTime: layerTime, layerSpeed: layerSpeed,
    transactionDuration: transactionDuration)
}

@Suite("Idle sync animation tracking")
struct IdleSyncAnimationTests {
  /// Whether `animation` is tracked for `seconds`, to within rounding.
  private func busy(_ animation: IdleSyncAnimation, _ seconds: Double) throws -> Bool {
    abs(try #require(animation.busySeconds) - seconds) < 1e-9
  }

  @Test("An animation without a delay keeps the process busy for its duration, or the transaction's when it has none")
  func undelayed() throws {
    #expect(try busy(timing(duration: 0.4), 0.4))
    // A zero begin time starts at the commit, whatever the layer's time.
    #expect(try busy(timing(duration: 0.4, layerTime: 3600), 0.4))
    #expect(try busy(timing(duration: 0, transactionDuration: 0.3), 0.3))
    #expect(try busy(timing(duration: 0, transactionDuration: 0), 0.25))
  }

  @Test("Repeats and autoreversing count in full")
  func repeats() throws {
    #expect(try busy(timing(duration: 0.2, repeatCount: 3), 0.2 * 3))
    #expect(try busy(timing(duration: 0.2, repeatDuration: 0.5, autoreverses: true), 1.0))
  }

  @Test("A delay UIKit adds, counted from the commit, is waited out before the animation runs")
  func relativeDelay() throws {
    // `UIView.animate(withDuration: 0.4, delay: 0.35)` adds beginTime 0.35 in relative mode, far below the layer's time.
    let reveal = timing(duration: 0.4, beginTime: 0.35, beginTimeIsRelative: true, layerTime: 3600)
    #expect(try busy(reveal, 0.75))
  }

  @Test("Where the runtime does not say how a begin time counts, one long past in the layer's time is a delay")
  func unknownBeginTimeMode() throws {
    #expect(try busy(timing(duration: 0.4, beginTime: 0.35, beginTimeModeKnown: false, layerTime: 3600), 0.75))
    #expect(try busy(timing(duration: 0.4, beginTime: 3600.35, beginTimeModeKnown: false, layerTime: 3600), 0.75))
    #expect(try busy(timing(duration: 0.4, beginTime: 3599.9, beginTimeModeKnown: false, layerTime: 3600), 0.3))
  }

  @Test("A begin time in the layer's own time is measured against the layer's time, not the host clock")
  func layerTimeBegin() throws {
    // A layer whose time runs 100 s ahead of the media clock, as after a pause and resume or a time offset.
    let ahead = timing(duration: 0.4, beginTime: 3700.35, layerTime: 3700)
    #expect(try busy(ahead, 0.75))
    // Already started: only what is left counts, and an animation that has ended is not tracked.
    #expect(try busy(timing(duration: 0.4, beginTime: 3599.9, layerTime: 3600), 0.3))
    #expect(timing(duration: 0.4, beginTime: 3599, layerTime: 3600).busySeconds == nil)
  }

  @Test("The animation runs at the layer's and its own speed; a delay in the layer's time at the layer's, and UIKit's in host time")
  func speeds() throws {
    let uiKit = timing(duration: 0.8, speed: 2, beginTime: 0.7, beginTimeIsRelative: true, layerSpeed: 2)
    #expect(try busy(uiKit, 0.7 + 0.2))
    let layerTime = timing(duration: 0.8, beginTime: 100.7, layerTime: 100, layerSpeed: 2)
    #expect(try busy(layerTime, 0.35 + 0.4))
    // Backwards takes as long.
    #expect(try busy(timing(duration: 0.4, speed: -1), 0.4))
  }

  @Test("Delay and duration are capped separately, so a short reveal after a short wait is not dropped")
  func capsApplySeparately() throws {
    let lateReveal = timing(duration: 0.5, beginTime: 1.8, beginTimeIsRelative: true)
    #expect(try busy(lateReveal, 2.3))
  }

  @Test("Only an animation whose time starts at the commit counts from it; a begin time in the layer's time does not move")
  func fromCommit() {
    #expect(timing(duration: 0.4).busyFromCommit)
    #expect(timing(duration: 0.4, beginTime: 0.35, beginTimeIsRelative: true, layerTime: 3600).busyFromCommit)
    #expect(timing(duration: 0.4, beginTime: 0.35, beginTimeModeKnown: false, layerTime: 3600).busyFromCommit)
    #expect(!timing(duration: 0.4, beginTime: 3600.35, layerTime: 3600).busyFromCommit)
    #expect(!timing(duration: 0.4, beginTime: 3599.9, beginTimeModeKnown: false, layerTime: 3600).busyFromCommit)
  }

  @Test("Spinners, loops, far-off starts and paused or reversed layers are not tracked, so a wait never hangs on them")
  func untracked() {
    #expect(timing(duration: 2.5).busySeconds == nil)
    #expect(timing(duration: 0.5, repeatCount: .infinity).busySeconds == nil)
    #expect(timing(duration: 0.5, repeatCount: .greatestFiniteMagnitude).busySeconds == nil)
    #expect(timing(duration: 0.3, beginTime: 10, beginTimeIsRelative: true).busySeconds == nil)
    #expect(timing(duration: 0.3, beginTime: 3610, layerTime: 3600).busySeconds == nil)
    #expect(timing(duration: 0.4, layerSpeed: 0).busySeconds == nil)
    #expect(timing(duration: 0.4, speed: 0).busySeconds == nil)
    #expect(timing(duration: 0.4, beginTime: 0.35, beginTimeIsRelative: true, layerSpeed: 0).busySeconds == nil)
    // A layer whose time runs backwards never reaches a begin time ahead of it.
    #expect(timing(duration: 0.4, beginTime: 3600.35, layerTime: 3600, layerSpeed: -1).busySeconds == nil)
    // A slowed layer stretches a short animation past the cap.
    #expect(timing(duration: 0.4, layerSpeed: 0.1).busySeconds == nil)
  }

  @Test("Finite animations added on a paused layer are watched for resume, while unpaused, scrubbed, or looping ones are not")
  func watchForResume() throws {
    // Paused layer (`layerSpeed == 0`): not busy while paused, but watched until resumed.
    let paused = timing(duration: 0.5, layerSpeed: 0)
    #expect(paused.busySeconds == nil)
    #expect(paused.watchForResume)

    // Once resumed with committed beginTime and layerTime, the remaining time is tracked accurately.
    let resumed = timing(duration: 0.5, beginTime: 10058.492, layerTime: 10058.498, layerSpeed: 1)
    #expect(try busy(resumed, 0.494))
    #expect(!resumed.watchForResume)

    // Negative controls: unpaused layers, speed == 0 (scrubbed) animations, and infinite loops are not watched.
    #expect(!timing(duration: 0.5, layerSpeed: 1).watchForResume)
    #expect(!timing(duration: 0.5, speed: 0, layerSpeed: 0).watchForResume)
    #expect(!timing(duration: 0.5, repeatCount: .infinity, layerSpeed: 0).watchForResume)
    #expect(!timing(duration: 0.5, repeatCount: Double(Float.greatestFiniteMagnitude), layerSpeed: 0).watchForResume)
    #expect(!timing(duration: 0.5, repeatDuration: .infinity, layerSpeed: 0).watchForResume)
    #expect(!timing(duration: .infinity, layerSpeed: 0).watchForResume)
    #expect(!timing(duration: .nan, layerSpeed: 0).watchForResume)

    // Already-finished animation (`removedOnCompletion = NO`) stays untracked both before pause and after resume.
    let expiredOnResume = timing(duration: 0.2, beginTime: 100.0, layerTime: 101.0, layerSpeed: 1)
    #expect(expiredOnResume.busySeconds == nil)
    #expect(!expiredOnResume.watchForResume)

    // Mid-flight pause/resume preserves remaining time, including reversed speed, autoreversing, and transaction default.
    #expect(timing(duration: 0, layerSpeed: 0, transactionDuration: 0.3).watchForResume)
    #expect(timing(duration: 0.5, speed: -1, layerSpeed: 0).watchForResume)
    #expect(timing(duration: 0.4, autoreverses: true, layerSpeed: 0).watchForResume)
    #expect(try busy(timing(duration: 0.9, beginTime: 100.0, layerTime: 100.4, layerSpeed: 1), 0.5))
  }
}

@Suite("Idle sync property animator tracking")
struct IdleSyncPropertyAnimatorTests {
  @Test("Running finite property animators and short delayed starts count as transitions")
  func runningAndDelayed() {
    #expect(IdleSyncPropertyAnimator.shouldTrack(duration: 0.3, isActive: true, isRunning: true))
    #expect(IdleSyncPropertyAnimator.shouldTrack(duration: 2.0, isActive: true, isRunning: true))
    // `startAnimationAfterDelay:` is active before the delay fires.
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, delay: 0.25, isActive: true, isRunning: false))
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, delay: 1.5, isActive: true, isRunning: false))
  }

  @Test("Paused, scrubbed, stopped, infinite, or over-cap property animators are ignored")
  func negativeControls() {
    // Scrubbed or paused interactive animator (`isRunning == false` with zero delay).
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, fractionComplete: 0.4, isActive: true, isRunning: false))
    // Inactive or stopped animator.
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: 0.3, isActive: false, isRunning: false))
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: 0.3, isActive: false, isRunning: true))
    // Non-finite, zero, negative, or > 2 s durations and delays.
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: 0, isActive: true, isRunning: true))
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: -0.3, isActive: true, isRunning: true))
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: .nan, isActive: true, isRunning: true))
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: .infinity, isActive: true, isRunning: true))
    #expect(!IdleSyncPropertyAnimator.shouldTrack(duration: 2.01, isActive: true, isRunning: true))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, delay: 1.8, isActive: true, isRunning: false))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, delay: 2.1, isActive: true, isRunning: false))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, delay: -0.1, isActive: true, isRunning: true))
  }

  @Test("Remaining fraction and interactive continuation durationFactor honor direction and the 2 s cap")
  func progressAndContinuation() {
    // Forward already finished, or reversed already at 0.
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, fractionComplete: 1.0, isReversed: false, isActive: true, isRunning: true))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, fractionComplete: 0.0, isReversed: true, isActive: true, isRunning: true))
    // Reversed mid-flight tracks remaining distance back to 0.
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, fractionComplete: 0.4, isReversed: true, isActive: true, isRunning: true))
    // A long duration with only 0.4 s remaining still fits within the 2 s cap.
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 4.0, fractionComplete: 0.9, isReversed: false, isActive: true, isRunning: true))
    // `continueAnimationWithTimingParameters:durationFactor:` scales `duration` by `durationFactor`, or uses `duration` when 0.
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, fractionComplete: 0.5, durationFactor: 0.6, isActive: true, isRunning: true))
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.3, fractionComplete: 0.5, durationFactor: 0, isActive: true, isRunning: true))
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 2.5, fractionComplete: 0.9, durationFactor: 0, isActive: true, isRunning: true))
    #expect(
      IdleSyncPropertyAnimator.shouldTrack(
        duration: 2.5, fractionComplete: 0.1, durationFactor: 0, isReversed: true, isActive: true, isRunning: true))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, fractionComplete: 0.5, durationFactor: 5.0, isActive: true, isRunning: true))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, fractionComplete: 0.5, durationFactor: -1.0, isActive: true, isRunning: true))
    #expect(
      !IdleSyncPropertyAnimator.shouldTrack(
        duration: 0.5, fractionComplete: 0.5, durationFactor: .nan, isActive: true, isRunning: true))
  }
}
