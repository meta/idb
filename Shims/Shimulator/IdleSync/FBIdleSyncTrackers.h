/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <stdbool.h>
#import <stdint.h>

// The trackers behind the Shimulator `idle` capability: what keeps this process busy. README.md has the rules.

typedef struct {
  // The main thread is in, or has finished within the settle window, work longer than the busy threshold.
  bool mainBusy;
  // A tracked Core Animation animation is running, or ended within the settle window.
  bool animating;
  // A scroll view in a window moved its content within the settle window.
  bool scrolling;
  // A display link delivered a frame within the settle window, unless it has delivered frames without a break for
  // longer than the cap.
  bool displayLinkActive;
  // The app ignores touch and key events, or stopped within the settle window.
  bool ignoringInteraction;
  // A view controller transition, or a scene or the app coming to the foreground, has not finished, or finished within
  // the settle window, unless it began longer ago than the cap.
  bool transitioning;
  // A view in a window moved or resized on the main thread within the settle window, unless changes have run without a
  // break for longer than the cap.
  bool layoutActive;
  // Wall-clock milliseconds when the process last finished handling the end of a touch sequence or a key press, or 0
  // if it never has.
  uint64_t lastInputAt;
  // Wall-clock milliseconds when the settle window after the last of these ended: when the current idle period
  // began, as observed from load. Meaningful only while none holds.
  uint64_t idleSince;
  // Wall-clock milliseconds when the sample was taken.
  uint64_t at;
} FBIdleSyncSample;

// What keeps the process busy now. Everything reads idle in a process that was not armed.
FBIdleSyncSample FBIdleSyncSampleNow(void);

// Main-thread work shorter than this is not counted as main-thread work; `FBIdleSyncDefaultBusyThresholdMs` until
// set.
void FBIdleSyncSetBusyThreshold(uint64_t milliseconds);

extern const uint64_t FBIdleSyncDefaultBusyThresholdMs;

// A Core Animation animation as it is added to a layer, for the Swift bootstrap's `FBIdleSyncMeasureAnimation`:
// its `CAMediaTiming` values, and the fields `IdleSyncAnimation` documents.
typedef struct {
  double duration;
  double repeatCount;
  double repeatDuration;
  bool autoreverses;
  double speed;
  double beginTime;
  bool beginTimeIsRelative;
  bool beginTimeModeKnown;
  double layerTime;
  double layerSpeed;
  double transactionDuration;
} FBIdleSyncAnimation;

// What `FBIdleSyncMeasureAnimation` answers: `IdleSyncAnimation.busySeconds`, negative when it is not tracked,
// `busyFromCommit`, and whether the layer should be watched until it resumes from `layerSpeed == 0`.
typedef struct {
  double seconds;
  bool fromCommit;
  bool watchForResume;
} FBIdleSyncAnimationBusy;

// Per-layer layout burst state passed to and returned from `FBIdleSyncEvaluateLayout`.
typedef struct {
  uint64_t runStartMs;
  uint64_t lastChangeMs;
  bool hasRun;
} FBIdleSyncLayoutRun;

// What `FBIdleSyncEvaluateLayout` answers: updated run state and whether `layout` counts as busy.
typedef struct {
  FBIdleSyncLayoutRun run;
  bool busy;
} FBIdleSyncLayoutResult;
