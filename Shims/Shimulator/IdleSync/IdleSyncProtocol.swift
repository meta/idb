/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

public enum ShimulatorIdleSync {
  public static let capability = "idle"
  /// Set to `1` in the launch environment of a process to measure. The shim reads it once, at load.
  public static let armedEnvironmentVariable = "IDB_IDLE_SYNC"
}

/// How the process measures itself while this host is connected.
public struct IdleSyncParameters: Codable, Equatable, Sendable {
  /// Main-thread work shorter than this many milliseconds does not count as main-thread work; `nil` takes the
  /// shim's own, 8 ms, which a timer with nothing to show stays under. Display link frames count however short.
  public let busyThresholdMs: UInt32?

  public init(busyThresholdMs: UInt32? = nil) {
    self.busyThresholdMs = busyThresholdMs
  }
}

/// What keeps a process busy. A state carries the raw values, so a host skips one it does not know.
public enum IdleSyncReason: String, CaseIterable, Sendable {
  /// Main-thread work longer than a timer tick.
  case main
  /// A Core Animation animation that ends within the tracked horizon.
  case animation
  /// A scroll view's content moving.
  case scroll
  /// The app ignoring touch and key events, which it drops rather than queues.
  case interaction
  /// A display link delivering frames, unless it has delivered them without a break for longer than 2 s.
  case displayLink
  /// A view controller transition, or a scene or the app coming to the foreground, that has not finished, unless it
  /// began more than 2 s ago.
  case transition
  /// A view in a window moving or resizing on the main thread, unless changes have run without a break for longer than
  /// 2 s.
  case layout
}

/// What a process reports whenever it goes busy or idle, or what keeps it busy changes.
public struct IdleSyncState: Codable, Equatable, Sendable {
  /// Wall-clock milliseconds, which a simulator process shares with its host, when the current idle period began;
  /// `nil` while busy.
  public let idleSince: UInt64?
  /// What keeps the process busy; empty while idle.
  public let reasons: [String]
  /// Wall-clock milliseconds when the process last finished handling the end of a touch sequence or a key press;
  /// absent until it has handled one.
  public let lastInputAt: UInt64?

  public init(idleSince: UInt64?, reasons: [String], lastInputAt: UInt64? = nil) {
    self.idleSince = idleSince
    self.reasons = reasons
    self.lastInputAt = lastInputAt
  }
}
