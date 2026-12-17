/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import ShimulatorIdleSyncCore
import Testing

@Suite("Idle sync layout tracking")
struct IdleSyncLayoutTests {
  @Test("Only finite moves or resizes larger than 0.5 pt mark layout busy")
  func threshold() {
    var run = IdleSyncLayoutRun()
    #expect(!IdleSyncLayout.exceedsThreshold(deltaA: 0, deltaB: 0))
    #expect(!IdleSyncLayout.exceedsThreshold(deltaA: 0.5, deltaB: -0.5))
    #expect(!IdleSyncLayout.exceedsThreshold(deltaA: .nan, deltaB: 10))
    #expect(!IdleSyncLayout.exceedsThreshold(deltaA: .infinity, deltaB: 0))
    #expect(!IdleSyncLayout.evaluate(deltaA: 0.5, deltaB: -0.5, nowMs: 110, run: &run))
    #expect(!run.hasRun)

    #expect(IdleSyncLayout.exceedsThreshold(deltaA: 0.51, deltaB: 0))
    #expect(IdleSyncLayout.evaluate(deltaA: 0.51, deltaB: 0, nowMs: 200, run: &run))
    #expect(IdleSyncLayout.evaluate(deltaA: 0, deltaB: -0.51, nowMs: 216, run: &run))
  }

  @Test("Continuous updates on one layer stop counting once the 2 s burst cap is reached")
  func twoSecondCap() {
    var run = IdleSyncLayoutRun()
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 1_000, run: &run))
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 1_500, run: &run))
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 2_200, run: &run))
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 2_999, run: &run))
    #expect(!IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 3_000, run: &run))
    #expect(!IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 3_500, run: &run))
  }

  @Test("A break longer than 1.5 s restarts the layer's run, while 1 Hz jitter stays in the same run")
  func breakGapRestartsRun() {
    var run = IdleSyncLayoutRun()
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 1_000, run: &run))
    // A 1 Hz timer with 50 ms jitter (1050 ms gap) stays in the same run and hits the 2 s cap.
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 2_050, run: &run))
    #expect(!IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 3_100, run: &run))
    // Exactly 1500 ms stays in the same run (still capped).
    #expect(!IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 4_600, run: &run))

    // A pause of 1501 ms begins a fresh run.
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 6_101, run: &run))
    #expect(run.runStartMs == 6_101)

    // A wall-clock step backwards also restarts the run safely.
    #expect(IdleSyncLayout.evaluate(deltaA: 4, deltaB: 0, nowMs: 6_000, run: &run))
    #expect(run.runStartMs == 6_000)
  }

  @Test("A capped layer does not mask a slide starting on another layer")
  func perLayerIsolation() {
    var ticker = IdleSyncLayoutRun()
    var slide = IdleSyncLayoutRun()
    #expect(IdleSyncLayout.evaluate(deltaA: 2, deltaB: 0, nowMs: 1_000, run: &ticker))
    #expect(IdleSyncLayout.evaluate(deltaA: 2, deltaB: 0, nowMs: 2_000, run: &ticker))
    #expect(!IdleSyncLayout.evaluate(deltaA: 2, deltaB: 0, nowMs: 3_000, run: &ticker))
    #expect(IdleSyncLayout.evaluate(deltaA: 12, deltaB: 0, nowMs: 3_000, run: &slide))
  }
}
