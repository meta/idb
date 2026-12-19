/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
internal import ShimulatorIdleSyncCore
internal import ShimulatorIdleSyncTrackers
internal import ShimulatorProtocol
import os

private struct TrackerProbe: IdleSyncProbe {
  func sample() -> IdleSyncSample {
    let sample = FBIdleSyncSampleNow()
    var reasons: [IdleSyncReason] = []
    for (holds, reason) in [
      (sample.mainBusy, IdleSyncReason.main), (sample.animating, .animation), (sample.scrolling, .scroll),
      (sample.ignoringInteraction, .interaction), (sample.displayLinkActive, .displayLink),
      (sample.transitioning, .transition), (sample.layoutActive, .layout),
    ] where holds {
      reasons.append(reason)
    }
    return IdleSyncSample(
      reasons: reasons, idleSince: sample.idleSince, lastInputAt: sample.lastInputAt == 0 ? nil : sample.lastInputAt,
      at: sample.at)
  }

  func setBusyThreshold(milliseconds: UInt32?) {
    FBIdleSyncSetBusyThreshold(milliseconds.map(UInt64.init) ?? FBIdleSyncDefaultBusyThresholdMs)
  }
}

/// Called by the Core Animation tracker for each animation added.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("FBIdleSyncMeasureAnimation")
func FBIdleSyncMeasureAnimation(_ animation: FBIdleSyncAnimation) -> FBIdleSyncAnimationBusy {
  let timing = IdleSyncAnimation(
    duration: animation.duration, repeatCount: animation.repeatCount, repeatDuration: animation.repeatDuration,
    autoreverses: animation.autoreverses, speed: animation.speed, beginTime: animation.beginTime,
    beginTimeIsRelative: animation.beginTimeIsRelative, beginTimeModeKnown: animation.beginTimeModeKnown,
    layerTime: animation.layerTime,
    layerSpeed: animation.layerSpeed, transactionDuration: animation.transactionDuration)
  return FBIdleSyncAnimationBusy(
    seconds: timing.busySeconds ?? -1,
    fromCommit: timing.busyFromCommit,
    watchForResume: timing.watchForResume)
}

/// Called by the layout geometry tracker before checking `layer.delegate` or associated objects.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("FBIdleSyncLayoutExceedsThreshold")
func FBIdleSyncLayoutExceedsThreshold(_ deltaA: Double, _ deltaB: Double) -> Bool {
  IdleSyncLayout.exceedsThreshold(deltaA: deltaA, deltaB: deltaB)
}

/// Called by the layout geometry tracker for each qualifying main-thread layer move or resize.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("FBIdleSyncEvaluateLayout")
func FBIdleSyncEvaluateLayout(
  _ deltaA: Double,
  _ deltaB: Double,
  _ nowMs: UInt64,
  _ previous: FBIdleSyncLayoutRun
) -> FBIdleSyncLayoutResult {
  var run = IdleSyncLayoutRun(
    runStartMs: previous.runStartMs,
    lastChangeMs: previous.lastChangeMs,
    hasRun: previous.hasRun)
  let busy = IdleSyncLayout.evaluate(
    deltaA: deltaA, deltaB: deltaB, nowMs: nowMs, run: &run)
  return FBIdleSyncLayoutResult(
    run: FBIdleSyncLayoutRun(
      runStartMs: run.runStartMs, lastChangeMs: run.lastChangeMs, hasRun: run.hasRun),
    busy: busy)
}

/// Called by the transition tracker when a `UIViewPropertyAnimator` starts or continues.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("FBIdleSyncShouldTrackPropertyAnimator")
func FBIdleSyncShouldTrackPropertyAnimator(
  _ duration: Double,
  _ delay: Double,
  _ fractionComplete: Double,
  _ durationFactor: Double,
  _ isReversed: Bool,
  _ isActive: Bool,
  _ isRunning: Bool
) -> Bool {
  IdleSyncPropertyAnimator.shouldTrack(
    duration: duration,
    delay: delay,
    fractionComplete: fractionComplete,
    durationFactor: durationFactor >= 0 ? durationFactor : nil,
    isReversed: isReversed,
    isActive: isActive,
    isRunning: isRunning)
}

/// Called once, at load, by an armed process; the trackers are already running.
// `@_cdecl`, not `@c @implementation`: the open-source build supports Swift 6.2.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("FBIdleSyncStartClient")
func FBIdleSyncStartClient() {
  let logger = Logger(subsystem: "com.facebook.idb", category: "idle-sync")
  guard let udid = ProcessInfo.processInfo.environment["SIMULATOR_UDID"], !udid.isEmpty else {
    logger.error("No simulator UDID is available to find the idle socket")
    return
  }
  let path = ShimulatorWireProtocol.socketPath(capability: ShimulatorIdleSync.capability, simulatorUDID: udid)
  Thread.detachNewThread {
    // A short poll, because a host waits on each change: the state reaches it at most this late.
    ShimulatorClient(
      socketPath: path,
      handler: IdleSyncController(probe: TrackerProbe()),
      pollIntervalMilliseconds: 10,
      log: { message in logger.log("\(message, privacy: .public)") }
    ).run()
  }
}
