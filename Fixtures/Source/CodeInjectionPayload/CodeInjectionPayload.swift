/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import Foundation
import UIKit

// Entry points that FBSimulatorCodeInjection's smoke tests inject into a Simulator process. Most
// read something only code running inside the process can know; one has the app change colour and
// click for a recording to capture. The shim finds them by C symbol with `dlsym`, which is why they
// are `@_cdecl`, calls them on its own thread with no arguments, and frees the C string they return.

private func returning(_ string: String) -> UnsafeMutablePointer<CChar>? {
  unsafe strdup(string)
}

/// The Simulator the process runs in, as the process itself sees it, then its bundle identifier
/// (empty for a process that is not an app).
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("CodeInjectionPayloadDescribeProcess")
public func describeProcess() -> UnsafeMutablePointer<CChar>? {
  let udid = ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? ""
  return unsafe returning("\(udid) \(Bundle.main.bundleIdentifier ?? "")")
}

/// How many views the app's windows hold right now, read on the main thread as UIKit requires.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("CodeInjectionPayloadCountViews")
public func countViews() -> UnsafeMutablePointer<CChar>? {
  let count = DispatchQueue.main.sync {
    // patternlint-disable-next-line swift-mainactor-assumeisolated
    MainActor.assumeIsolated {
      UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .reduce(0) { $0 + viewCount(in: $1) }
    }
  }
  return unsafe returning(String(count))
}

@MainActor
private func viewCount(in view: UIView) -> Int {
  view.subviews.reduce(1) { $0 + viewCount(in: $1) }
}

private final class InjectionCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func increment() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private let injections = InjectionCounter()

/// How many times this entry point has run in the process, so a later session can see state an
/// earlier one left behind.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("CodeInjectionPayloadCountInjections")
public func countInjections() -> UnsafeMutablePointer<CChar>? {
  unsafe returning(String(injections.increment()))
}

/// How many times `CodeInjectionPayloadChangeColourAndClick` changes the screen's colour and clicks,
/// and how far apart.
private let changeCount = 8
private let changeInterval: TimeInterval = 0.5
/// A new window takes longer to appear than a colour takes to change, so the overlay is up, showing
/// its first colour, this long before the first change.
private let overlayLead: TimeInterval = 1
/// The click is ten cycles of a 1 kHz sine at half of full scale.
private let clickFrequency = 1_000.0
private let clickPeak: Float = 0.5

/// Covers the screen in blue, then turns it green, blue, green… and plays a click at the moment of
/// each change, `changeCount` times, so that a recording of the app can show whether its sound keeps
/// step with its picture. Each colour holds until the next change, so a recording that misses frames
/// sees a change late but still sees it. Blue and green, because no app the payload is injected into
/// fills the middle of the screen with either, so only the overlay does. Returns the number of
/// changes and the click's peak, or what failed.
// patternlint-disable-next-line cdecl-unsupported
@_cdecl("CodeInjectionPayloadChangeColourAndClick")
public func changeColourAndClick() -> UnsafeMutablePointer<CChar>? {
  let clicks: ClickPlayer
  do {
    clicks = try ClickPlayer()
  } catch {
    return unsafe returning("error: \(error)")
  }
  defer { clicks.stop() }
  guard let overlay = onMain({ Overlay() }) else {
    return unsafe returning("error: the app has no window scene to cover")
  }
  Thread.sleep(forTimeInterval: overlayLead)
  for change in 0..<changeCount {
    onMain { overlay.show(green: change.isMultiple(of: 2)) }
    clicks.click()
    Thread.sleep(forTimeInterval: changeInterval)
  }
  onMain { overlay.remove() }
  return unsafe returning("\(changeCount) \(clickPeak)")
}

private func onMain<T: Sendable>(_ body: @MainActor () -> T) -> T {
  DispatchQueue.main.sync {
    // patternlint-disable-next-line swift-mainactor-assumeisolated
    MainActor.assumeIsolated(body)
  }
}

/// A window over the app's own, blue or green.
@MainActor
private final class Overlay {
  private let window: UIWindow

  init?() {
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
      return nil
    }
    window = UIWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.backgroundColor = .blue
    window.isHidden = false
  }

  func show(green: Bool) {
    window.backgroundColor = green ? .green : .blue
  }

  func remove() {
    window.isHidden = true
  }
}

private final class ClickPlayer {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let buffer: AVAudioPCMBuffer

  init() throws {
    try AVAudioSession.sharedInstance().setCategory(.playback)
    try AVAudioSession.sharedInstance().setActive(true)
    let format = engine.outputNode.outputFormat(forBus: 0)
    guard
      let standard = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: standard, frameCapacity: AVAudioFrameCount(format.sampleRate * 10 / clickFrequency)),
      let channels = unsafe buffer.floatChannelData
    else {
      throw ClickError.noBuffer
    }
    buffer.frameLength = buffer.frameCapacity
    for frame in 0..<Int(buffer.frameLength) {
      let sample = clickPeak * Float(sin(2 * Double.pi * clickFrequency * Double(frame) / format.sampleRate))
      unsafe channels[0][frame] = sample
      unsafe channels[1][frame] = sample
    }
    self.buffer = buffer
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: standard)
    try engine.start()
    player.play()
  }

  func click() {
    player.scheduleBuffer(buffer, completionHandler: nil)
  }

  func stop() {
    player.stop()
    engine.stop()
  }
}

private enum ClickError: Error {
  case noBuffer
}
