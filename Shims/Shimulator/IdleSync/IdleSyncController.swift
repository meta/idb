/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation
import ShimulatorProtocol

/// One evaluation of what keeps the process busy.
public struct IdleSyncSample: Equatable, Sendable {
  /// Empty when nothing does.
  public let reasons: [IdleSyncReason]
  /// Wall-clock milliseconds when the current idle period began, as the trackers recorded it from load; read only
  /// while `reasons` is empty.
  public let idleSince: UInt64
  /// See `IdleSyncState.lastInputAt`.
  public let lastInputAt: UInt64?
  /// Wall-clock milliseconds when it was taken.
  public let at: UInt64

  public init(
    reasons: [IdleSyncReason], idleSince: UInt64, lastInputAt: UInt64? = nil, at: UInt64
  ) {
    self.reasons = reasons
    self.idleSince = idleSince
    self.lastInputAt = lastInputAt
    self.at = at
  }
}

/// A Core Animation animation as it is added to a layer, and how long it keeps the process busy. Times are in seconds.
public struct IdleSyncAnimation {
  /// An animation that runs longer than this is a spinner or a loop, which never ends while the UI waits.
  private static let longestTrackedSeconds = 2.0
  /// An animation that starts later than this is scheduled work, like a timer, which does not keep the process busy.
  private static let longestTrackedDelaySeconds = 2.0

  /// One cycle; 0 takes the enclosing transaction's.
  private let duration: Double
  private let repeatCount: Double
  private let repeatDuration: Double
  private let autoreverses: Bool
  private let speed: Double
  /// In the layer's time, or, when `beginTimeIsRelative`, seconds of host time from when the transaction commits: how
  /// UIKit adds an animation with a delay. 0 starts it when the transaction commits.
  private let beginTime: Double
  private let beginTimeIsRelative: Bool
  /// Whether the runtime says how `beginTime` counts. Without it, a positive begin time that would already have passed
  /// in the layer's time, which is never worth adding, is taken as a delay.
  private let beginTimeModeKnown: Bool
  /// The layer's time now.
  private let layerTime: Double
  /// How fast the layer's time runs against the host clock: the product of its and its ancestors' speeds.
  private let layerSpeed: Double
  /// The enclosing transaction's duration.
  private let transactionDuration: Double

  public init(
    duration: Double, repeatCount: Double, repeatDuration: Double, autoreverses: Bool, speed: Double,
    beginTime: Double, beginTimeIsRelative: Bool, beginTimeModeKnown: Bool, layerTime: Double, layerSpeed: Double,
    transactionDuration: Double
  ) {
    self.duration = duration
    self.repeatCount = repeatCount
    self.repeatDuration = repeatDuration
    self.autoreverses = autoreverses
    self.speed = speed
    self.beginTime = beginTime
    self.beginTimeIsRelative = beginTimeIsRelative
    self.beginTimeModeKnown = beginTimeModeKnown
    self.layerTime = layerTime
    self.layerSpeed = layerSpeed
    self.transactionDuration = transactionDuration
  }

  /// How long from now until it ends, waiting out any delay first; `nil` when it is not tracked: it runs or waits too
  /// long, repeats forever, has already ended, or its layer's time stands still or runs backwards towards a begin
  /// time in it.
  public var busySeconds: Double? { busy?.seconds }

  /// Whether `busySeconds` counts from when the transaction commits, rather than from a begin time in the layer's
  /// time, which the commit does not move.
  public var busyFromCommit: Bool { busy?.fromCommit ?? false }

  /// Whether this animation was added on a paused layer (`layerSpeed == 0`) and could keep the process busy once the
  /// layer resumes. Infinite loops and `speed == 0` animations are excluded up front.
  public var watchForResume: Bool {
    guard layerSpeed == 0, speed != 0, speed.isFinite, duration.isFinite else {
      return false
    }
    guard repeatCount.isFinite, repeatCount < Double(Float.greatestFiniteMagnitude), repeatDuration.isFinite else {
      return false
    }
    let total = totalDuration
    return total.isFinite && total < Double(Float.greatestFiniteMagnitude)
  }

  private var totalDuration: Double {
    var cycle = duration > 0 ? duration : transactionDuration
    if cycle <= 0 {
      cycle = 0.25
    }
    var total = cycle
    if repeatDuration > 0 {
      total = repeatDuration
    } else if repeatCount > 1 {
      total = cycle * repeatCount
    }
    if autoreverses {
      total *= 2
    }
    return total
  }

  private var busy: (seconds: Double, fromCommit: Bool)? {
    let total = totalDuration
    // A negative speed plays backwards, which takes as long.
    let clockSpeed = abs(layerSpeed)
    guard clockSpeed > 0, speed != 0 else {
      return nil
    }
    let running = total / (clockSpeed * abs(speed))
    guard running.isFinite, running <= Self.longestTrackedSeconds else {
      return nil
    }
    // Seconds until it starts, negative once it has: a begin time in the layer's time is reached at the layer's speed.
    var start = 0.0
    var fromCommit = true
    if beginTimeIsRelative {
      start = beginTime
    } else if beginTime != 0 {
      guard layerSpeed > 0 else {
        return nil
      }
      start = (beginTime - layerTime) / layerSpeed
      fromCommit = false
      if !beginTimeModeKnown, beginTime > 0, start + running <= 0 {
        start = beginTime
        fromCommit = true
      }
    }
    // An animation that has already ended keeps nothing busy.
    guard start.isFinite, start <= Self.longestTrackedDelaySeconds, start + running > 0 else {
      return nil
    }
    return (start + running, fromCommit)
  }
}

/// Per-layer burst state for `IdleSyncLayout.evaluate`.
public struct IdleSyncLayoutRun: Equatable, Sendable {
  public var runStartMs: UInt64
  public var lastChangeMs: UInt64
  public var hasRun: Bool

  public init(runStartMs: UInt64 = 0, lastChangeMs: UInt64 = 0, hasRun: Bool = false) {
    self.runStartMs = runStartMs
    self.lastChangeMs = lastChangeMs
    self.hasRun = hasRun
  }
}

/// Decides whether a `CALayer` geometry change (`setPosition:` or `setBounds:`) keeps the process busy.
public enum IdleSyncLayout {
  /// Sub-half-point changes are layout jitter rather than visible movement.
  public static let thresholdPt: Double = 0.5
  /// A pause longer than this restarts the layer's burst; 1.5 s gives 1 Hz tickers headroom so jitter stays capped.
  public static let breakGapMs: UInt64 = 1_500
  /// Uninterrupted changes on one layer longer than this are tickers or progress loops, capped per layer.
  public static let longestTrackedMs: UInt64 = 2_000

  /// Single source of truth for the finite > 0.5 pt threshold, called by the Objective-C tracker before any view or
  /// associated-object lookup.
  public static func exceedsThreshold(deltaA: Double, deltaB: Double) -> Bool {
    deltaA.isFinite && deltaB.isFinite && (abs(deltaA) > thresholdPt || abs(deltaB) > thresholdPt)
  }

  /// Evaluates one qualifying geometry change, updating `run` when the delta exceeds the threshold and returning
  /// whether `layout` is busy.
  public static func evaluate(
    deltaA: Double,
    deltaB: Double,
    nowMs: UInt64,
    run: inout IdleSyncLayoutRun
  ) -> Bool {
    guard exceedsThreshold(deltaA: deltaA, deltaB: deltaB) else {
      return false
    }
    if !run.hasRun || nowMs < run.lastChangeMs || nowMs - run.lastChangeMs > breakGapMs {
      run.runStartMs = nowMs
      run.hasRun = true
    }
    run.lastChangeMs = nowMs
    return nowMs >= run.runStartMs && nowMs - run.runStartMs < longestTrackedMs
  }
}

/// Decides whether starting or continuing a `UIViewPropertyAnimator` keeps the process busy as a transition.
public enum IdleSyncPropertyAnimator {
  /// Animators running longer than this are ambient loops or long reveals rather than transitions.
  private static let longestTrackedSeconds: Double = 2.0
  /// Delayed starts beyond this are scheduled work rather than an in-flight transition.
  private static let longestTrackedDelaySeconds: Double = 2.0

  public static func shouldTrack(
    duration: Double,
    delay: Double = 0,
    fractionComplete: Double = 0,
    durationFactor: Double? = nil,
    isReversed: Bool = false,
    isActive: Bool,
    isRunning: Bool
  ) -> Bool {
    guard isActive,
      duration.isFinite, duration > 0,
      delay.isFinite, delay >= 0, delay <= longestTrackedDelaySeconds,
      fractionComplete.isFinite
    else {
      return false
    }
    // Undelayed starts and continuations must be running; paused or scrubbed animators stay untracked.
    if delay == 0, !isRunning {
      return false
    }
    let clampedFraction = min(max(fractionComplete, 0), 1)
    let remainingFraction = isReversed ? clampedFraction : (1.0 - clampedFraction)
    let remaining: Double
    if let factor = durationFactor {
      guard factor.isFinite, factor >= 0 else {
        return false
      }
      // When `durationFactor == 0`, UIKit derives the remaining time from the current progress.
      remaining = factor == 0 ? duration * remainingFraction : duration * factor
    } else {
      remaining = duration * remainingFraction
    }
    guard remaining.isFinite, remaining > 0 else {
      return false
    }
    return delay + remaining <= longestTrackedSeconds
  }
}

/// The trackers the controller reads; the shim's observe the main run loop, Core Animation, scrolling, display links,
/// transitions, layout changes and whether the app ignores input.
public protocol IdleSyncProbe {
  func sample() -> IdleSyncSample
  /// `nil` restores the trackers' own threshold.
  func setBusyThreshold(milliseconds: UInt32?)
}

/// Reports the process's state to the host each time it changes. The trackers run from load, so an idle period that
/// began before the host connected is reported from when it began, unless the busy threshold changed since.
public final class IdleSyncController: ShimulatorMethodHandler {
  public struct Admission: Sendable {}

  private let probe: any IdleSyncProbe
  /// The threshold the trackers run with; `nil` is their own.
  private var busyThresholdMs: UInt32?
  /// Work the current threshold counts may have gone unrecorded under the previous one, so no idle period is dated
  /// before the first sample after a change.
  private var historyStart: UInt64 = 0
  private var thresholdChanged = false

  public init(probe: any IdleSyncProbe) {
    self.probe = probe
  }

  public func start(_ parameters: IdleSyncParameters) throws -> Admission {
    setBusyThreshold(parameters.busyThresholdMs)
    return Admission()
  }

  /// The next host may ask for another threshold, or none.
  public func stop(_ admission: Admission) {
    setBusyThreshold(nil)
  }

  public func poll(_ admission: Admission) -> ShimulatorMethodUpdate? {
    let state = currentState()
    // Sorted keys keep equal states byte-identical, so the client sends each state once.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let payload = try? encoder.encode(state) else { return nil }
    return ShimulatorMethodUpdate(.accepted, payload: payload)
  }

  func currentState() -> IdleSyncState {
    let sample = probe.sample()
    if thresholdChanged {
      historyStart = sample.at
      thresholdChanged = false
    }
    let idleSince = sample.reasons.isEmpty ? min(max(sample.idleSince, historyStart), sample.at) : nil
    return IdleSyncState(
      idleSince: idleSince, reasons: sample.reasons.map(\.rawValue),
      lastInputAt: sample.lastInputAt)
  }

  private func setBusyThreshold(_ milliseconds: UInt32?) {
    probe.setBusyThreshold(milliseconds: milliseconds)
    if milliseconds != busyThresholdMs {
      busyThresholdMs = milliseconds
      thresholdChanged = true
    }
  }
}
