/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

// What keeps the process busy, observed from load in a process armed with `IDB_IDLE_SYNC=1`. README.md has the rules.

#import <TargetConditionals.h>

#import "FBIdleSyncTrackers.h"

#if TARGET_OS_IPHONE

 #import <objc/runtime.h>
 #import <os/lock.h>
 #import <pthread.h>
 #import <stdatomic.h>
 #import <sys/time.h>

 #import <Foundation/Foundation.h>
 #import <QuartzCore/QuartzCore.h>
 #import <UIKit/UIKit.h>

const uint64_t FBIdleSyncDefaultBusyThresholdMs = 8;

// How long every condition must have stopped holding before the process counts as idle.
static const uint64_t FBIdleQuietWindowMs = 100;
// A display link that has delivered frames without a break for longer than this drives a loop, for the same reason.
static const uint64_t FBIdleLongestTrackedFramesMs = 2000;
// On the main thread, a gap in a link's frames shorter than this is not a break: the main thread was stalled, which
// the main run loop tracker counts itself.
static const uint64_t FBIdleLongestMainThreadStallMs = 1000;

// Main thread work shorter than this is not counted as main thread work. Display link frames are counted by their own
// tracker, however short.
static _Atomic(uint64_t) sBusyThresholdMs = FBIdleSyncDefaultBusyThresholdMs;
static _Atomic(bool) sMainAwake = false;
static _Atomic(uint64_t) sMainWakeAtMs = 0;
static _Atomic(uint64_t) sMainLastWorkEndMs = 0;
static _Atomic(uint64_t) sAnimationsUntilMs = 0;
// The longest an animation added on the main thread in the current wake keeps the process busy, counted from when
// the wake's transaction commits, before the main run loop sleeps. Only the main thread touches it.
static uint64_t sMainAnimationsPendingMs = 0;
static _Atomic(uint64_t) sLastScrollMs = 0;
static _Atomic(uint64_t) sLastLayoutMs = 0;
static _Atomic(uint64_t) sLastFrameMs = 0;
static _Atomic(int) sFramesInProgress = 0;
// Whether the app ignores touch and key events (`-[UIApplication beginIgnoringInteractionEvents]`, which UIKit also
// counts through during some transitions), as last seen on the main thread, and when it last stopped.
static _Atomic(bool) sIgnoringInteraction = false;
static _Atomic(uint64_t) sInteractionResumedMs = 0;
// When the app last finished handling the end of a touch sequence or a key press, so a host that
// sent input can tell it has been handled.
static _Atomic(uint64_t) sLastInputMs = 0;
// Main thread time spent answering the host's own reads of the UI in the current wake: a read must
// not make the app look busy to the question asked right after it.
static _Atomic(uint64_t) sReadMsInWake = 0;
static _Atomic(uint64_t) sReadingSinceMs = 0;

// Implemented by the Swift bootstrap, which runs the Shimulator client.
extern void FBIdleSyncStartClient(void);
// Implemented by the Swift bootstrap: how long from now an animation keeps the process busy.
extern FBIdleSyncAnimationBusy FBIdleSyncMeasureAnimation(FBIdleSyncAnimation animation);
// Implemented by the Swift bootstrap: single source of truth for the layout geometry delta threshold.
extern bool FBIdleSyncLayoutExceedsThreshold(double deltaA, double deltaB);
// Implemented by the Swift bootstrap: whether a layer geometry change counts as busy, updating its per-layer run.
extern FBIdleSyncLayoutResult FBIdleSyncEvaluateLayout(
  double deltaA,
  double deltaB,
  uint64_t nowMs,
  FBIdleSyncLayoutRun previous
);
// Implemented by the Swift bootstrap: whether a running or delayed `UIViewPropertyAnimator` counts as a transition.
extern bool FBIdleSyncShouldTrackPropertyAnimator(
  double duration,
  double delay,
  double fractionComplete,
  double durationFactor,
  bool isReversed,
  bool isActive,
  bool isRunning
);

static uint64_t FBIdleNowMs(void)
{
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return (uint64_t)tv.tv_sec * 1000 + (uint64_t)tv.tv_usec / 1000;
}

// Raises `value` to `ms`, never lowering it: writers on several threads can arrive out of order.
static void FBIdleStoreLatest(_Atomic(uint64_t) *value, uint64_t ms)
{
  uint64_t current = atomic_load(value);
  while (ms > current && !atomic_compare_exchange_weak(value, &current, ms)) {}
}

 #pragma mark - Main run loop

// The flag changes only on the main thread, so reading it at each wake and sleep sees every period it is set across
// a sleep; a period inside one wake is covered by that wake's work.
static void FBIdleNoteInteraction(uint64_t now)
{
  // Deprecated for apps, but still the count `beginIgnoringInteractionEvents` keeps.
  #pragma clang diagnostic push
  #pragma clang diagnostic ignored "-Wdeprecated-declarations"
  bool ignoring = UIApplication.sharedApplication.isIgnoringInteractionEvents;
  #pragma clang diagnostic pop
  if (atomic_exchange(&sIgnoringInteraction, ignoring) && !ignoring) {
    atomic_store(&sInteractionResumedMs, now);
  }
}

static void FBIdleDrainResumedLayers(uint64_t now);
static void FBIdleFlushMainRecentPending(uint64_t now);

static void FBIdleObserveMainRunLoop(void)
{
  CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
    kCFAllocatorDefault,
    kCFRunLoopAfterWaiting | kCFRunLoopBeforeWaiting,
    true,
    LONG_MAX,
    ^(CFRunLoopObserverRef _, CFRunLoopActivity activity) {
      uint64_t now = FBIdleNowMs();
      if (activity == kCFRunLoopAfterWaiting) {
        // A read happens within one wake, so none is in progress as a new one begins.
        atomic_store(&sReadingSinceMs, 0);
        atomic_store(&sReadMsInWake, 0);
        atomic_store(&sMainWakeAtMs, now);
        atomic_store(&sMainAwake, true);
        FBIdleNoteInteraction(now);
      } else {
        FBIdleNoteInteraction(now);
        // Core Animation has committed the wake's transaction by now: this observer runs after its own.
        FBIdleDrainResumedLayers(now);
        if (sMainAnimationsPendingMs != 0) {
          FBIdleStoreLatest(&sAnimationsUntilMs, now + sMainAnimationsPendingMs);
          sMainAnimationsPendingMs = 0;
          FBIdleFlushMainRecentPending(now);
        }
        // A wall clock that stepped back reads as no work, rather than as work that never ends.
        uint64_t wakeAt = atomic_load(&sMainWakeAtMs);
        uint64_t work = now > wakeAt ? now - wakeAt : 0;
        uint64_t read = atomic_load(&sReadMsInWake);
        work = work > read ? work - read : 0;
        atomic_store(&sReadMsInWake, 0);
        if (work >= atomic_load(&sBusyThresholdMs)) {
          atomic_store(&sMainLastWorkEndMs, now);
        }
        atomic_store(&sMainAwake, false);
      }
    });
  CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
  CFRelease(observer);
}

 #pragma mark - Core Animation

static void (*sOriginalAddAnimation)(id, SEL, CAAnimation *, NSString *);
static void (*sOriginalLayerSetSpeed)(id, SEL, float);

// Per-paused-ancestor watch list attached to a paused layer (`speed == 0`) via associated object. Isolating watches
// per paused ancestor prevents an unrelated paused/scrubbed subtree from crowding out a transition's window layer, and
// keeping pending drains in a separate weak table prevents new paused adds from evicting resumed layers before drain.
@interface FBIdlePausedWatchList : NSObject
{
  @public
  NSHashTable<CALayer *> *_layers;
}
@end

@implementation FBIdlePausedWatchList

- (instancetype)init
{
  if (self = [super init]) {
    _layers = [[NSHashTable alloc]
               initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
               capacity:4];
  }
  return self;
}

- (void)dealloc
{
  [_layers release];
  [super dealloc];
}

@end

static const char FBIdlePausedWatchKey = 0;
static const NSUInteger FBIdleMaxWatchedPerAncestor = 256;
static const NSUInteger FBIdleMaxPendingDrain = 1024;
static os_unfair_lock sPausedLayersLock = OS_UNFAIR_LOCK_INIT;
static NSHashTable<CALayer *> *sPendingDrainLayers;
static _Atomic(bool) sHasPendingDrain = false;

// Main-thread-only lock-free ring of recently tracked animated layers (deduplicated per layer) and their deadlines, so
// pausing an ancestor layer (`setSpeed: !=0 -> 0`) on the main thread can promote still-live main-thread descendant
// animations without locking on normal unpaused `addAnimation:forKey:` calls or walking the layer tree.
static const NSUInteger FBIdleMainRecentLayersCap = 64;
static NSPointerArray *sMainRecentLayers;
// Raw pointer tags for allocation-free lookup; never dereferenced — every tag hit is verified against the weak slot.
static uintptr_t sMainRecentPtrs[FBIdleMainRecentLayersCap];
static uint64_t sMainRecentUntilMs[FBIdleMainRecentLayersCap];
static uint64_t sMainRecentPendingMs[FBIdleMainRecentLayersCap];
static uint64_t sMainRecentSeq[FBIdleMainRecentLayersCap];
static uint64_t sMainRecentNextSeq = 1;

static void FBIdleRecordMainRecentLayer(CALayer *layer, uint64_t now, uint64_t untilMs, uint64_t pendingMs)
{
  if (sMainRecentLayers == nil) {
    return;
  }
  uintptr_t ptr = (uintptr_t)(void *)layer;
  NSUInteger expiredSlot = NSNotFound;
  NSUInteger oldestSlot = 0;
  uint64_t oldestSeq = UINT64_MAX;
  for (NSUInteger i = 0; i < FBIdleMainRecentLayersCap; i++) {
    if (sMainRecentPtrs[i] == ptr) {
      bool sameLayer = false;
      @autoreleasepool {
        sameLayer = [sMainRecentLayers pointerAtIndex:i] == (void *)layer;
      }
      if (sameLayer) {
        sMainRecentUntilMs[i] = MAX(sMainRecentUntilMs[i], untilMs);
        sMainRecentPendingMs[i] = MAX(sMainRecentPendingMs[i], pendingMs);
      } else {
        // Prior layer at this address deallocated and a new layer reused it: reset deadlines rather than merging.
        [sMainRecentLayers replacePointerAtIndex:i withPointer:(void *)layer];
        sMainRecentUntilMs[i] = untilMs;
        sMainRecentPendingMs[i] = pendingMs;
      }
      sMainRecentSeq[i] = sMainRecentNextSeq++;
      return;
    }
    if (expiredSlot == NSNotFound && sMainRecentPendingMs[i] == 0 && sMainRecentUntilMs[i] <= now) {
      expiredSlot = i;
    }
    if (sMainRecentSeq[i] < oldestSeq) {
      oldestSeq = sMainRecentSeq[i];
      oldestSlot = i;
    }
  }
  NSUInteger slot = (expiredSlot != NSNotFound) ? expiredSlot : oldestSlot;
  [sMainRecentLayers replacePointerAtIndex:slot withPointer:(void *)layer];
  sMainRecentPtrs[slot] = ptr;
  sMainRecentUntilMs[slot] = untilMs;
  sMainRecentPendingMs[slot] = pendingMs;
  sMainRecentSeq[slot] = sMainRecentNextSeq++;
}

static void FBIdleFlushMainRecentPending(uint64_t now)
{
  for (NSUInteger i = 0; i < FBIdleMainRecentLayersCap; i++) {
    uint64_t pending = sMainRecentPendingMs[i];
    if (pending != 0) {
      sMainRecentUntilMs[i] = MAX(sMainRecentUntilMs[i], now + pending);
      sMainRecentPendingMs[i] = 0;
    }
  }
}

// Core Animation's private `beginTimeMode`: "relative" counts `beginTime` from when the transaction commits, which is
// how UIKit adds an animation with a delay.
@interface CAAnimation (FBIdleBeginTimeMode)
@property (nonatomic, readonly, copy) NSString *beginTimeMode;
@end

static BOOL sAnimationsHaveBeginTimeMode;

// The product of the speeds of the layer and its ancestors: how fast its time runs against the host clock. 0 when the
// layer or an ancestor is paused: its time stands still, so its animations never end.
static double FBIdleEffectiveSpeed(CALayer *layer)
{
  double speed = 1;
  for (CALayer *ancestor = layer; ancestor != nil; ancestor = ancestor.superlayer) {
    speed *= ancestor.speed;
  }
  return speed;
}

// The innermost ancestor (or `layer` itself) whose `speed == 0`, or `nil` when unpaused.
static CALayer *FBIdleFirstPausedAncestor(CALayer *layer)
{
  for (CALayer *ancestor = layer; ancestor != nil; ancestor = ancestor.superlayer) {
    if (ancestor.speed == 0) {
      return ancestor;
    }
  }
  return nil;
}

static void FBIdleWakeMainForDrain(void)
{
  if (pthread_main_np() == 0) {
    dispatch_async(dispatch_get_main_queue(), ^{});
  }
}

static void FBIdleEnqueuePendingDrainLayer(CALayer *layer)
{
  os_unfair_lock_lock(&sPausedLayersLock);
  if (sPendingDrainLayers != nil && sPendingDrainLayers.count < FBIdleMaxPendingDrain) {
    [sPendingDrainLayers addObject:layer];
    atomic_store(&sHasPendingDrain, true);
  }
  os_unfair_lock_unlock(&sPausedLayersLock);
  FBIdleWakeMainForDrain();
}

static void FBIdleWatchLayerOnAncestor(CALayer *layer, CALayer *ancestor)
{
  if (ancestor == nil) {
    return;
  }
  FBIdlePausedWatchList *list = objc_getAssociatedObject(ancestor, &FBIdlePausedWatchKey);
  FBIdlePausedWatchList *created = nil;
  if (list == nil) {
    created = [[FBIdlePausedWatchList alloc] init];
  }
  // Pool outside the lock so any autoreleased `allObjects` during dead-slot compaction drains after unlock.
  @autoreleasepool {
    os_unfair_lock_lock(&sPausedLayersLock);
    list = objc_getAssociatedObject(ancestor, &FBIdlePausedWatchKey);
    if (list == nil && created != nil) {
      objc_setAssociatedObject(ancestor, &FBIdlePausedWatchKey, created, OBJC_ASSOCIATION_RETAIN);
      list = created;
    }
    if (list != nil) {
      if (list->_layers.count >= FBIdleMaxWatchedPerAncestor && ![list->_layers containsObject:layer]) {
        // Reclaim zeroed weak slots before enforcing the per-ancestor bound.
        NSArray<CALayer *> *live = list->_layers.allObjects;
        [list->_layers removeAllObjects];
        for (CALayer *candidate in live) {
          [list->_layers addObject:candidate];
        }
      }
      if (list->_layers.count < FBIdleMaxWatchedPerAncestor || [list->_layers containsObject:layer]) {
        [list->_layers addObject:layer];
      }
    }
    os_unfair_lock_unlock(&sPausedLayersLock);
  }
  [created release];
  // Re-check outside the lock so a concurrent resume of `ancestor` that ran before `layer` was attached still drains.
  if (ancestor.speed != 0) {
    FBIdleEnqueuePendingDrainLayer(layer);
  }
}

// Whether `animation`'s begin time counts from when the transaction commits; `nil` when the runtime does not say. The
// getter is private, so a runtime where it raises reads as one that does not say, rather than crashing the app.
static NSNumber *FBIdleBeginTimeIsRelative(CAAnimation *animation)
{
  if (!sAnimationsHaveBeginTimeMode) {
    return nil;
  }
  @try {
    id mode = animation.beginTimeMode;
    return @([mode isKindOfClass:[NSString class]] && [mode isEqualToString:@"relative"]);
  } @catch (NSException *exception) {
    return nil;
  }
}

static FBIdleSyncAnimationBusy FBIdleMeasureLayerAnimation(CALayer *layer, CAAnimation *animation)
{
  double beginTime = animation.beginTime;
  NSNumber *mode = beginTime != 0 ? FBIdleBeginTimeIsRelative(animation) : @NO;
  BOOL relative = mode.boolValue;
  FBIdleSyncAnimation timing = {
    .duration = animation.duration,
    .repeatCount = animation.repeatCount,
    .repeatDuration = animation.repeatDuration,
    .autoreverses = animation.autoreverses,
    .speed = animation.speed,
    .beginTime = beginTime,
    .beginTimeIsRelative = relative,
    .beginTimeModeKnown = mode != nil,
    // Read only for a begin time in the layer's own time, the only kind measured against it.
    .layerTime = beginTime != 0 && !relative ? [layer convertTime:CACurrentMediaTime() fromLayer:nil] : 0,
    .layerSpeed = FBIdleEffectiveSpeed(layer),
    .transactionDuration = animation.duration > 0 ? 0 : [CATransaction animationDuration],
  };
  return FBIdleSyncMeasureAnimation(timing);
}

static void FBIdleRecordAnimation(CALayer *layer,
                                  CAAnimation *animation,
                                  uint64_t now,
                                  bool allowWatchPaused,
                                  bool recordMainRecent
)
{
  if (animation == nil) {
    return;
  }
  FBIdleSyncAnimationBusy busy = FBIdleMeasureLayerAnimation(layer, animation);
  if (busy.seconds < 0) {
    if (allowWatchPaused && busy.watchForResume) {
      CALayer *pausedAncestor = FBIdleFirstPausedAncestor(layer);
      if (pausedAncestor != nil) {
        FBIdleWatchLayerOnAncestor(layer, pausedAncestor);
      } else {
        // Resumed concurrently between measuring `layerSpeed == 0` and walking ancestors.
        FBIdleEnqueuePendingDrainLayer(layer);
      }
    }
    return;
  }
  uint64_t milliseconds = (uint64_t)(busy.seconds * 1000);
  uint64_t untilMs = now + milliseconds;
  FBIdleStoreLatest(&sAnimationsUntilMs, untilMs);
  if (pthread_main_np() != 0) {
    // Its time may start when the transaction commits, which on the main thread can be well after it is added.
    if (busy.fromCommit) {
      sMainAnimationsPendingMs = MAX(sMainAnimationsPendingMs, milliseconds);
    }
    if (recordMainRecent) {
      FBIdleRecordMainRecentLayer(layer, now, untilMs, busy.fromCommit ? milliseconds : 0);
    }
  }
}

static void FBIdleAddAnimation(CALayer *layer, SEL selector, CAAnimation *animation, NSString *key)
{
  sOriginalAddAnimation(layer, selector, animation, key);
  if (animation == nil) {
    return;
  }
  // Core Animation does not expose nil-keyed animations via `layer.animationKeys`, so only keyed animations can be
  // re-measured on resume.
  bool keyed = key != nil;
  FBIdleRecordAnimation(layer, animation, FBIdleNowMs(), keyed, keyed);
}

static void FBIdleLayerSetSpeed(CALayer *layer, SEL selector, float speed)
{
  float previous = layer.speed;
  bool watchOnPause = false;
  if (previous != 0 && speed == 0) {
    @autoreleasepool {
      for (NSString *key in layer.animationKeys) {
        CAAnimation *animation = [layer animationForKey:key];
        if (animation != nil && FBIdleMeasureLayerAnimation(layer, animation).seconds >= 0) {
          watchOnPause = true;
          break;
        }
      }
    }
  }
  sOriginalLayerSetSpeed(layer, selector, speed);
  float updated = layer.speed;
  if (previous == 0 && updated != 0) {
    FBIdlePausedWatchList *list = objc_getAssociatedObject(layer, &FBIdlePausedWatchKey);
    if (list != nil) {
      bool moved = false;
      @autoreleasepool {
        os_unfair_lock_lock(&sPausedLayersLock);
        if (sPendingDrainLayers != nil && list->_layers.count > 0) {
          for (CALayer *watched in list->_layers.allObjects) {
            if (sPendingDrainLayers.count < FBIdleMaxPendingDrain) {
              [sPendingDrainLayers addObject:watched];
            }
          }
          [list->_layers removeAllObjects];
          atomic_store(&sHasPendingDrain, sPendingDrainLayers.count > 0);
          moved = true;
        }
        os_unfair_lock_unlock(&sPausedLayersLock);
      }
      if (moved) {
        FBIdleWakeMainForDrain();
      }
    }
  } else if (previous != 0 && updated == 0) {
    if (watchOnPause) {
      FBIdleWatchLayerOnAncestor(layer, layer);
    }
    // Promote any recently tracked main-thread descendant whose innermost paused ancestor is now `layer`.
    if (pthread_main_np() != 0 && sMainRecentLayers != nil) {
      uint64_t now = FBIdleNowMs();
      @autoreleasepool {
        for (NSUInteger i = 0; i < FBIdleMainRecentLayersCap; i++) {
          if (sMainRecentPendingMs[i] == 0 && sMainRecentUntilMs[i] <= now) {
            continue;
          }
          CALayer *candidate = (CALayer *)[sMainRecentLayers pointerAtIndex:i];
          if (candidate == nil) {
            sMainRecentPtrs[i] = 0;
            sMainRecentUntilMs[i] = 0;
            sMainRecentPendingMs[i] = 0;
            sMainRecentSeq[i] = 0;
            continue;
          }
          if (candidate != layer && candidate.animationKeys.count > 0) {
            CALayer *pausedAncestor = FBIdleFirstPausedAncestor(candidate);
            if (pausedAncestor != nil) {
              FBIdleWatchLayerOnAncestor(candidate, pausedAncestor);
            }
          }
        }
      }
    }
  }
}

static const uint8_t FBIdleMaxMainDrainWakeRetries = 2;
static uint8_t sMainDrainWakeRetries = 0;

// Re-measures animations on watched layers whose paused ancestor resumed, after Core Animation commits and any paired
// `timeOffset`/`beginTime` resume adjustment has finished. Runs on the main thread at `kCFRunLoopBeforeWaiting`.
static void FBIdleDrainResumedLayers(uint64_t now)
{
  if (!atomic_load(&sHasPendingDrain)) {
    sMainDrainWakeRetries = 0;
    return;
  }
  @autoreleasepool {
    for (int pass = 0; pass < 2 && atomic_load(&sHasPendingDrain); pass++) {
      NSHashTable<CALayer *> *fresh =
      [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                  capacity:8];
      os_unfair_lock_lock(&sPausedLayersLock);
      NSHashTable<CALayer *> *drained = sPendingDrainLayers;
      sPendingDrainLayers = fresh;
      atomic_store(&sHasPendingDrain, false);
      os_unfair_lock_unlock(&sPausedLayersLock);

      for (CALayer *layer in drained.allObjects) {
        NSArray<NSString *> *keys = layer.animationKeys;
        if (keys.count == 0) {
          continue;
        }
        CALayer *stillPaused = FBIdleFirstPausedAncestor(layer);
        if (stillPaused != nil) {
          // Still paused by an outer ancestor or re-paused in the same wake: re-attach to the active paused ancestor.
          FBIdleWatchLayerOnAncestor(layer, stillPaused);
          continue;
        }
        for (NSString *key in keys) {
          FBIdleRecordAnimation(layer, [layer animationForKey:key], now, false, true);
        }
      }
      [drained release];
    }
  }
  if (!atomic_load(&sHasPendingDrain)) {
    sMainDrainWakeRetries = 0;
  } else if (sMainDrainWakeRetries < FBIdleMaxMainDrainWakeRetries) {
    // A concurrent resume re-enqueued on the final pass; schedule a bounded follow-up wake without busy-spinning.
    sMainDrainWakeRetries++;
    dispatch_async(dispatch_get_main_queue(), ^{});
  }
}

static void FBIdleObserveAnimations(void)
{
  sPendingDrainLayers =
  [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                              capacity:8];
  sMainRecentLayers = [[NSPointerArray alloc]
                       initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
  sMainRecentLayers.count = FBIdleMainRecentLayersCap;
  Method method = class_getInstanceMethod([CALayer class], @selector(addAnimation:forKey:));
  // Set before the swap, so a call that races it never reaches an unset original or an unread mode.
  Method mode = class_getInstanceMethod([CAAnimation class], @selector(beginTimeMode));
  char *modeType = mode == NULL ? NULL : method_copyReturnType(mode);
  sAnimationsHaveBeginTimeMode = modeType != NULL && modeType[0] == '@';
  free(modeType);
  sOriginalAddAnimation = (void *)method_getImplementation(method);
  method_setImplementation(method, (IMP)FBIdleAddAnimation);

  Method setSpeed = class_getInstanceMethod([CALayer class], @selector(setSpeed:));
  if (setSpeed != NULL) {
    sOriginalLayerSetSpeed = (void *)method_getImplementation(setSpeed);
    method_setImplementation(setSpeed, (IMP)FBIdleLayerSetSpeed);
  }
}

 #pragma mark - Host reads

// A host that reads the UI through the accessibility label of one of the app's own classes, built on the main
// thread, names it in `IDB_IDLE_SYNC_HOST_READ_CLASS`; that time is the host's, not the app's.
static id (*sOriginalDumpLabel)(id, SEL);

static id FBIdleDumpLabel(id dump, SEL selector)
{
  // Only a read on the main thread takes time from the main run loop's wake.
  if (pthread_main_np() == 0) {
    return sOriginalDumpLabel(dump, selector);
  }
  uint64_t start = FBIdleNowMs();
  atomic_store(&sReadingSinceMs, start);
  id label = nil;
  @try {
    label = sOriginalDumpLabel(dump, selector);
  } @finally {
    // A wall clock that stepped back during the read counts it as taking no time, which leaves the wake's work
    // counted. In progress is cleared before the read is added as finished, so a sample never counts it as both, and
    // it is cleared however the read ends.
    uint64_t end = FBIdleNowMs();
    atomic_store(&sReadingSinceMs, 0);
    atomic_fetch_add(&sReadMsInWake, end > start ? end - start : 0);
  }
  return label;
}

static void FBIdleObserveHostReads(void)
{
  const char *name = getenv("IDB_IDLE_SYNC_HOST_READ_CLASS");
  if (name == NULL || name[0] == '\0') {
    return;
  }
  NSString *className = [NSString stringWithUTF8String:name];
  if (className == nil) {
    return;
  }
  // An app class the host names; the shim cannot link it.
  // patternlint-disable-next-line fb-link-class-from-string
  Class dumpClass = NSClassFromString(className);
  Method method = dumpClass == Nil ? NULL : class_getInstanceMethod(dumpClass, @selector(accessibilityLabel));
  if (method != NULL) {
    sOriginalDumpLabel = (void *)method_getImplementation(method);
    method_setImplementation(method, (IMP)FBIdleDumpLabel);
  }
}

 #pragma mark - Input

static void (*sOriginalSendEvent)(id, SEL, UIEvent *);

// Whether `event` ends a touch sequence or a key press: every touch or press in it has ended or been cancelled.
static bool FBIdleIsInputEnd(UIEvent *event)
{
  if (event.type == UIEventTypeTouches) {
    NSSet<UITouch *> *touches = event.allTouches;
    if (touches.count == 0) {
      return false;
    }
    for (UITouch *touch in touches) {
      if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) {
        return false;
      }
    }
    return true;
  }
  if (event.type == UIEventTypePresses && [event isKindOfClass:[UIPressesEvent class]]) {
    NSSet<UIPress *> *presses = ((UIPressesEvent *)event).allPresses;
    if (presses.count == 0) {
      return false;
    }
    for (UIPress *press in presses) {
      if (press.phase != UIPressPhaseEnded && press.phase != UIPressPhaseCancelled) {
        return false;
      }
    }
    return true;
  }
  return false;
}

static void FBIdleSendEvent(UIApplication *application, SEL selector, UIEvent *event)
{
  bool end = FBIdleIsInputEnd(event);
  sOriginalSendEvent(application, selector, event);
  if (end) {
    atomic_store(&sLastInputMs, FBIdleNowMs());
  }
}

static void FBIdleObserveInput(void)
{
  Method method = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
  if (method == NULL) {
    return;
  }
  sOriginalSendEvent = (void *)method_getImplementation(method);
  method_setImplementation(method, (IMP)FBIdleSendEvent);
}

 #pragma mark - Scrolling

static void (*sOriginalSetContentOffset)(id, SEL, CGPoint);

static void FBIdleSetContentOffset(id scrollView, SEL selector, CGPoint offset)
{
  CGPoint previous = [(UIScrollView *)scrollView contentOffset];
  sOriginalSetContentOffset(scrollView, selector, offset);
  // The offset the setter settled on, which may differ from the one asked for.
  CGPoint updated = [(UIScrollView *)scrollView contentOffset];
  if (!CGPointEqualToPoint(previous, updated) && [(UIScrollView *)scrollView window] != nil) {
    atomic_store(&sLastScrollMs, FBIdleNowMs());
  }
}

static void FBIdleObserveScrolling(void)
{
  Method method = class_getInstanceMethod([UIScrollView class], @selector(setContentOffset:));
  if (method == NULL) {
    return;
  }
  sOriginalSetContentOffset = (void *)method_getImplementation(method);
  method_setImplementation(method, (IMP)FBIdleSetContentOffset);
}

 #pragma mark - Layout geometry

@interface FBIdleLayoutRun : NSObject
{
  @public
  FBIdleSyncLayoutRun _state;
}
@end

@implementation FBIdleLayoutRun
@end

static void (*sOriginalLayerSetPosition)(id, SEL, CGPoint);
static void (*sOriginalLayerSetBounds)(id, SEL, CGRect);
static const char FBIdleLayoutRunKey = 0;

static void FBIdleNoteLayoutDelta(CALayer *layer, double deltaA, double deltaB)
{
  // Reject non-finite or sub-threshold deltas before walking to the view/window or touching associated objects.
  if (!FBIdleSyncLayoutExceedsThreshold(deltaA, deltaB)) {
    return;
  }
  id delegate = layer.delegate;
  if (![delegate isKindOfClass:[UIView class]] || ((UIView *)delegate).window == nil) {
    return;
  }
  uint64_t now = FBIdleNowMs();
  FBIdleLayoutRun *run = objc_getAssociatedObject(layer, &FBIdleLayoutRunKey);
  if (run == nil) {
    run = [[FBIdleLayoutRun alloc] init];
    objc_setAssociatedObject(layer, &FBIdleLayoutRunKey, run, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [run release];
  }
  FBIdleSyncLayoutResult result = FBIdleSyncEvaluateLayout(deltaA, deltaB, now, run->_state);
  run->_state = result.run;
  if (result.busy) {
    atomic_store(&sLastLayoutMs, now);
  }
}

static void FBIdleLayerSetPosition(CALayer *layer, SEL selector, CGPoint position)
{
  // Return before reading geometry when off the main thread, during a host read, or on a detached layer.
  if (pthread_main_np() == 0 || atomic_load(&sReadingSinceMs) != 0 || layer.superlayer == nil) {
    sOriginalLayerSetPosition(layer, selector, position);
    return;
  }
  CGPoint previous = layer.position;
  sOriginalLayerSetPosition(layer, selector, position);
  CGPoint updated = layer.position;
  FBIdleNoteLayoutDelta(layer, updated.x - previous.x, updated.y - previous.y);
}

static void FBIdleLayerSetBounds(CALayer *layer, SEL selector, CGRect bounds)
{
  if (pthread_main_np() == 0 || atomic_load(&sReadingSinceMs) != 0 || layer.superlayer == nil) {
    sOriginalLayerSetBounds(layer, selector, bounds);
    return;
  }
  CGRect previous = layer.bounds;
  sOriginalLayerSetBounds(layer, selector, bounds);
  CGRect updated = layer.bounds;
  FBIdleNoteLayoutDelta(
    layer,
    updated.size.width - previous.size.width,
    updated.size.height - previous.size.height
  );
}

static void FBIdleObserveLayout(void)
{
  Method setPos = class_getInstanceMethod([CALayer class], @selector(setPosition:));
  if (setPos != NULL) {
    sOriginalLayerSetPosition = (void *)method_getImplementation(setPos);
    method_setImplementation(setPos, (IMP)FBIdleLayerSetPosition);
  }
  Method setBounds = class_getInstanceMethod([CALayer class], @selector(setBounds:));
  if (setBounds != NULL) {
    sOriginalLayerSetBounds = (void *)method_getImplementation(setBounds);
    method_setImplementation(setBounds, (IMP)FBIdleLayerSetBounds);
  }
}

 #pragma mark - Display links

// Whether the app has resumed a paused display link since its last frame. Held by the link as well as its stand-in,
// so a pause can reach it without the link's target, and it holds nothing itself.
@interface FBIdleLinkResume : NSObject
{
  @public
  _Atomic(bool) _resumed;
}
@end

@implementation FBIdleLinkResume
@end

// Stands in as a display link's target and notes each frame the link delivers, on whatever thread runs it, before
// passing it on. A paused, removed or invalidated link delivers nothing; only a resume is noted, to start a new run.
@interface FBIdleDisplayLinkTarget : NSObject
@property (nonatomic, readonly) FBIdleLinkResume *resume;
@end

@implementation FBIdleDisplayLinkTarget
{
  id _target;
  SEL _selector;
  FBIdleLinkResume *_resume;
  _Atomic(uint64_t) _runStartMs;
  _Atomic(uint64_t) _lastFrameEndMs;
}

- (instancetype)initWithTarget:(id)target selector:(SEL)selector
{
  if (self = [super init]) {
    _target = [target retain];
    _selector = selector;
    _resume = [[FBIdleLinkResume alloc] init];
  }
  return self;
}

- (void)dealloc
{
  [_resume release];
  [_target release];
  [super dealloc];
}

- (FBIdleLinkResume *)resume
{
  return _resume;
}

- (void)frame:(CADisplayLink *)link
{
  // A link that delivers fewer than two frames per settle window is a timer, not frame-by-frame work, and is not
  // tracked; for the others, the settle window after a frame always covers the next one.
  uint64_t intervalMs = (uint64_t)(MAX(0, link.targetTimestamp - link.timestamp) * 1000);
  bool tracked = 2 * intervalMs <= FBIdleQuietWindowMs;
  bool counted = false;
  if (tracked) {
    uint64_t start = FBIdleNowMs();
    uint64_t previousEnd = atomic_load(&_lastFrameEndMs);
    // A resumed link, a wall clock that stepped back, or a break since the last frame ended starts a new run of
    // frames. Off the main thread nothing else sees the thread's work, so any gap longer than the settle window is a
    // break there.
    uint64_t longestGap = pthread_main_np() != 0 ? FBIdleLongestMainThreadStallMs : FBIdleQuietWindowMs;
    bool resumed = atomic_exchange(&_resume->_resumed, false);
    if (resumed || start < previousEnd || start - previousEnd > longestGap) {
      atomic_store(&_runStartMs, start);
    }
    counted = start - atomic_load(&_runStartMs) < FBIdleLongestTrackedFramesMs;
  }
  // A counted frame holds while its callback runs, however long, and through the settle window after it.
  if (counted) {
    atomic_fetch_add(&sFramesInProgress, 1);
  }
  // A callback that invalidates the link releases the link's only reference to this stand-in, and with it the app's
  // target.
  [self retain];
  @try {
    [_target performSelector:_selector withObject:link];
  } @finally {
    // However the callback ends, so a frame never stays in progress.
    uint64_t end = FBIdleNowMs();
    if (tracked) {
      atomic_store(&_lastFrameEndMs, end);
    }
    [self release];
    if (counted) {
      FBIdleStoreLatest(&sLastFrameMs, end);
      atomic_fetch_sub(&sFramesInProgress, 1);
    }
  }
}

@end

static id (*sOriginalDisplayLink)(id, SEL, id, SEL);
static id (*sOriginalScreenDisplayLink)(id, SEL, id, SEL);
static void (*sOriginalSetPaused)(id, SEL, BOOL);
static const char FBIdleLinkResumeKey = 0;

static id FBIdleKeepResume(id link, FBIdleDisplayLinkTarget *standIn)
{
  if (link != nil) {
    objc_setAssociatedObject(link, &FBIdleLinkResumeKey, standIn.resume, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  return link;
}

static id FBIdleDisplayLink(id cls, SEL selector, id target, SEL action)
{
  FBIdleDisplayLinkTarget *standIn =
  [[[FBIdleDisplayLinkTarget alloc] initWithTarget:target selector:action] autorelease];
  return FBIdleKeepResume(sOriginalDisplayLink(cls, selector, standIn, @selector(frame:)), standIn);
}

static id FBIdleScreenDisplayLink(id screen, SEL selector, id target, SEL action)
{
  FBIdleDisplayLinkTarget *standIn =
  [[[FBIdleDisplayLinkTarget alloc] initWithTarget:target selector:action] autorelease];
  return FBIdleKeepResume(sOriginalScreenDisplayLink(screen, selector, standIn, @selector(frame:)), standIn);
}

static void FBIdleSetPaused(CADisplayLink *link, SEL selector, BOOL paused)
{
  if (!paused && link.paused) {
    FBIdleLinkResume *resume = objc_getAssociatedObject(link, &FBIdleLinkResumeKey);
    if (resume != nil) {
      atomic_store(&resume->_resumed, true);
    }
  }
  sOriginalSetPaused(link, selector, paused);
}

// The public ways to make a display link.
static void FBIdleObserveDisplayLinks(void)
{
  Method link = class_getClassMethod([CADisplayLink class], @selector(displayLinkWithTarget:selector:));
  if (link != NULL) {
    sOriginalDisplayLink = (void *)method_getImplementation(link);
    method_setImplementation(link, (IMP)FBIdleDisplayLink);
  }
  Method screen = class_getInstanceMethod([UIScreen class], @selector(displayLinkWithTarget:selector:));
  if (screen != NULL) {
    sOriginalScreenDisplayLink = (void *)method_getImplementation(screen);
    method_setImplementation(screen, (IMP)FBIdleScreenDisplayLink);
  }
  Method setPaused = class_getInstanceMethod([CADisplayLink class], @selector(setPaused:));
  if (setPaused != NULL) {
    sOriginalSetPaused = (void *)method_getImplementation(setPaused);
    method_setImplementation(setPaused, (IMP)FBIdleSetPaused);
  }
}

 #pragma mark - Transitions

// A view controller transition, or a scene or the app coming to the foreground, that has begun and not ended. Only
// the main thread reads or changes `sTransitions` and `sActivations`.
@interface FBIdleTransition : NSObject
{
  @public
  uint64_t _startMs;
  bool _ended;
}
@end

@implementation FBIdleTransition
@end

static NSMutableSet<FBIdleTransition *> *sTransitions;
// Scenes and the app coming to the foreground, by the object their notifications carry, which is held weakly.
static NSMapTable *sActivations;
// The latest time an unfinished transition stops counting, or 0 when none is unfinished; written on the main thread.
static _Atomic(uint64_t) sTransitionsUntilMs = 0;
static _Atomic(uint64_t) sTransitionEndedMs = 0;
static const char FBIdleTransitionKey = 0;

// A transition that has not ended within this long is stuck, as when a custom transition never completes, and stops
// counting.
static const uint64_t FBIdleLongestTrackedTransitionMs = 2000;

static uint64_t FBIdleTransitionDeadline(FBIdleTransition *transition)
{
  return transition->_startMs + FBIdleLongestTrackedTransitionMs;
}

// A transition past its deadline stops counting there: its deadline becomes the latest end, stored before the
// published deadline it raised is lowered, which a sample reads first, so a sample in between sees one or the other.
static void FBIdlePublishTransitions(uint64_t now)
{
  uint64_t until = 0;
  for (FBIdleTransition *transition in [[sTransitions copy] autorelease]) {
    uint64_t deadline = FBIdleTransitionDeadline(transition);
    if (deadline <= now) {
      [sTransitions removeObject:transition];
      FBIdleStoreLatest(&sTransitionEndedMs, deadline);
    } else {
      until = MAX(until, deadline);
    }
  }
  for (id object in [[sActivations keyEnumerator] allObjects]) {
    FBIdleTransition *transition = [sActivations objectForKey:object];
    if (transition == nil || ![sTransitions containsObject:transition]) {
      [sActivations removeObjectForKey:object];
    }
  }
  atomic_store(&sTransitionsUntilMs, until);
}

static FBIdleTransition *FBIdleBeginTransition(void)
{
  uint64_t now = FBIdleNowMs();
  FBIdleTransition *transition = [[[FBIdleTransition alloc] init] autorelease];
  transition->_startMs = now;
  [sTransitions addObject:transition];
  FBIdlePublishTransitions(now);
  return transition;
}

static void FBIdleEndTransition(FBIdleTransition *transition)
{
  if (transition == nil || transition->_ended) {
    return;
  }
  transition->_ended = true;
  if (![sTransitions containsObject:transition]) {
    // Already past its deadline, where it stopped counting.
    return;
  }
  uint64_t now = FBIdleNowMs();
  [sTransitions removeObject:transition];
  FBIdleStoreLatest(&sTransitionEndedMs, MIN(now, FBIdleTransitionDeadline(transition)));
  FBIdlePublishTransitions(now);
}

static void (*sOriginalViewWillAppear)(id, SEL, BOOL);
static void (*sOriginalViewWillDisappear)(id, SEL, BOOL);

// The view controllers a transition moves share its coordinator, which runs the completion once the transition
// finishes or is cancelled. The coordinator holds the transition; nothing here holds a view controller.
static void FBIdleNoteTransitionCoordinator(UIViewController *viewController)
{
  if (pthread_main_np() == 0) {
    return;
  }
  id<UIViewControllerTransitionCoordinator> coordinator = viewController.transitionCoordinator;
  if (coordinator == nil || objc_getAssociatedObject(coordinator, &FBIdleTransitionKey) != nil) {
    return;
  }
  FBIdleTransition *transition = FBIdleBeginTransition();
  objc_setAssociatedObject(coordinator, &FBIdleTransitionKey, transition, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  BOOL queued = [coordinator
                 animateAlongsideTransition:nil
                 completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> context) {
                   if (pthread_main_np() != 0) {
                     FBIdleEndTransition(transition);
                   } else {
                     dispatch_async(dispatch_get_main_queue(), ^{
                       FBIdleEndTransition(transition);
                     });
                   }
                 }];
  if (!queued) {
    FBIdleEndTransition(transition);
  }
}

static void FBIdleViewWillAppear(UIViewController *viewController, SEL selector, BOOL animated)
{
  sOriginalViewWillAppear(viewController, selector, animated);
  FBIdleNoteTransitionCoordinator(viewController);
}

static void FBIdleViewWillDisappear(UIViewController *viewController, SEL selector, BOOL animated)
{
  sOriginalViewWillDisappear(viewController, selector, animated);
  FBIdleNoteTransitionCoordinator(viewController);
}

static void (*sOriginalNavPushViewController)(id, SEL, UIViewController *, BOOL);
static UIViewController *(*sOriginalNavPopViewController)(id, SEL, BOOL);
static NSArray<UIViewController *> *(*sOriginalNavPopToViewController)(id, SEL, UIViewController *, BOOL);
static NSArray<UIViewController *> *(*sOriginalNavPopToRootViewController)(id, SEL, BOOL);

static void FBIdleNavPushViewController(UINavigationController *navigationController,
                                        SEL selector,
                                        UIViewController *viewController,
                                        BOOL animated
)
{
  sOriginalNavPushViewController(navigationController, selector, viewController, animated);
  if (animated) {
    FBIdleNoteTransitionCoordinator(navigationController);
  }
}

static UIViewController *FBIdleNavPopViewController(UINavigationController *navigationController,
                                                    SEL selector,
                                                    BOOL animated
)
{
  UIViewController *popped = sOriginalNavPopViewController(navigationController, selector, animated);
  if (animated && popped != nil) {
    FBIdleNoteTransitionCoordinator(navigationController);
  }
  return popped;
}

static NSArray<UIViewController *> *FBIdleNavPopToViewController(UINavigationController *navigationController,
                                                                 SEL selector,
                                                                 UIViewController *viewController,
                                                                 BOOL animated
)
{
  NSArray<UIViewController *> *popped =
  sOriginalNavPopToViewController(navigationController, selector, viewController, animated);
  if (animated && popped.count > 0) {
    FBIdleNoteTransitionCoordinator(navigationController);
  }
  return popped;
}

static NSArray<UIViewController *> *FBIdleNavPopToRootViewController(UINavigationController *navigationController,
                                                                     SEL selector,
                                                                     BOOL animated
)
{
  NSArray<UIViewController *> *popped = sOriginalNavPopToRootViewController(navigationController, selector, animated);
  if (animated && popped.count > 0) {
    FBIdleNoteTransitionCoordinator(navigationController);
  }
  return popped;
}

// Holds an animator's active transition so deallocating an unfinished animator ends it immediately instead of waiting
// for the 2 s transition deadline.
@interface FBIdlePropertyAnimatorToken : NSObject
{
  @public
  FBIdleTransition *_transition;
}
- (instancetype)initWithTransition:(FBIdleTransition *)transition;
@end

@implementation FBIdlePropertyAnimatorToken

- (instancetype)initWithTransition:(FBIdleTransition *)transition
{
  if (self = [super init]) {
    _transition = [transition retain];
  }
  return self;
}

- (void)dealloc
{
  FBIdleTransition *transition = _transition;
  _transition = nil;
  if (transition != nil) {
    if (pthread_main_np() != 0) {
      FBIdleEndTransition(transition);
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        FBIdleEndTransition(transition);
      });
    }
    [transition release];
  }
  [super dealloc];
}

@end

static const char FBIdlePropertyAnimatorKey = 0;
static void (*sOriginalAnimatorStart)(id, SEL);
static void (*sOriginalAnimatorStartAfterDelay)(id, SEL, NSTimeInterval);
static void (*sOriginalAnimatorContinue)(id, SEL, id<UITimingCurveProvider>, CGFloat);
static void (*sOriginalAnimatorPause)(id, SEL);
static void (*sOriginalAnimatorStop)(id, SEL, BOOL);

static void FBIdleEndPropertyAnimator(UIViewPropertyAnimator *animator)
{
  if (pthread_main_np() == 0) {
    return;
  }
  FBIdlePropertyAnimatorToken *token = objc_getAssociatedObject(animator, &FBIdlePropertyAnimatorKey);
  if (token != nil) {
    [token retain];
    objc_setAssociatedObject(animator, &FBIdlePropertyAnimatorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    FBIdleEndTransition(token->_transition);
    [token release];
  }
}

static void FBIdleTrackPropertyAnimator(UIViewPropertyAnimator *animator, double delay, double durationFactor)
{
  if (pthread_main_np() == 0) {
    return;
  }
  if (!FBIdleSyncShouldTrackPropertyAnimator(
    animator.duration,
    delay,
    animator.fractionComplete,
    durationFactor,
    animator.isReversed,
    animator.state == UIViewAnimatingStateActive,
    animator.isRunning
      )) {
    FBIdleEndPropertyAnimator(animator);
    return;
  }
  FBIdlePropertyAnimatorToken *existing = objc_getAssociatedObject(animator, &FBIdlePropertyAnimatorKey);
  if (existing != nil && existing->_transition != nil && !existing->_transition->_ended && [sTransitions containsObject:existing->_transition]) {
    return;
  }
  FBIdleTransition *transition = FBIdleBeginTransition();
  FBIdlePropertyAnimatorToken *token = [[FBIdlePropertyAnimatorToken alloc] initWithTransition:transition];
  objc_setAssociatedObject(animator, &FBIdlePropertyAnimatorKey, token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [token release];
  [animator addCompletion:^(__unused UIViewAnimatingPosition position) {
    if (pthread_main_np() != 0) {
      FBIdleEndTransition(transition);
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        FBIdleEndTransition(transition);
      });
    }
  }];
}

static void FBIdleAnimatorStart(UIViewPropertyAnimator *animator, SEL selector)
{
  sOriginalAnimatorStart(animator, selector);
  FBIdleTrackPropertyAnimator(animator, 0.0, -1.0);
}

static void FBIdleAnimatorStartAfterDelay(UIViewPropertyAnimator *animator, SEL selector, NSTimeInterval delay)
{
  sOriginalAnimatorStartAfterDelay(animator, selector, delay);
  FBIdleTrackPropertyAnimator(animator, delay, -1.0);
}

static void FBIdleAnimatorContinue(UIViewPropertyAnimator *animator,
                                   SEL selector,
                                   id<UITimingCurveProvider> parameters,
                                   CGFloat durationFactor
)
{
  sOriginalAnimatorContinue(animator, selector, parameters, durationFactor);
  FBIdleTrackPropertyAnimator(animator, 0.0, durationFactor);
}

static void FBIdleAnimatorPause(UIViewPropertyAnimator *animator, SEL selector)
{
  sOriginalAnimatorPause(animator, selector);
  FBIdleEndPropertyAnimator(animator);
}

static void FBIdleAnimatorStop(UIViewPropertyAnimator *animator, SEL selector, BOOL withoutFinishing)
{
  sOriginalAnimatorStop(animator, selector, withoutFinishing);
  FBIdleEndPropertyAnimator(animator);
}

static void FBIdleBeginActivation(NSNotification *notification)
{
  if (notification.object == nil) {
    return;
  }
  // One that never ended is replaced, so each time the object comes to the foreground is tracked from its start.
  FBIdleTransition *previous = [sActivations objectForKey:notification.object];
  if (previous != nil) {
    [sTransitions removeObject:previous];
  }
  [sActivations setObject:FBIdleBeginTransition() forKey:notification.object];
}

static void FBIdleEndActivation(NSNotification *notification)
{
  if (notification.object == nil) {
    return;
  }
  FBIdleTransition *transition = [sActivations objectForKey:notification.object];
  if (transition != nil) {
    [transition retain];
    [sActivations removeObjectForKey:notification.object];
    FBIdleEndTransition(transition);
    [transition release];
  }
}

// The observers stay registered for the life of the process.
static NSMutableArray<id<NSObject>> *sNotificationObservers;

static void FBIdleObserveNotifications(NSArray<NSNotificationName> *names, void (*handler)(NSNotification *))
{
  for (NSNotificationName name in names) {
    id<NSObject> observer = [NSNotificationCenter.defaultCenter addObserverForName:name
                                                                            object:nil
                                                                             queue:nil
                                                                        usingBlock:^(NSNotification *notification) {
                                                                          if (pthread_main_np() != 0) {
                                                                            handler(notification);
                                                                          }
                                                                        }];
    [sNotificationObservers addObject:observer];
  }
}

static void FBIdleObserveTransitions(void)
{
  sTransitions = [[NSMutableSet alloc] init];
  sNotificationObservers = [[NSMutableArray alloc] init];
  sActivations =
  [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                            valueOptions:NSPointerFunctionsStrongMemory
                                capacity:2];
  Method willAppear = class_getInstanceMethod([UIViewController class], @selector(viewWillAppear:));
  if (willAppear != NULL) {
    sOriginalViewWillAppear = (void *)method_getImplementation(willAppear);
    method_setImplementation(willAppear, (IMP)FBIdleViewWillAppear);
  }
  Method willDisappear = class_getInstanceMethod([UIViewController class], @selector(viewWillDisappear:));
  if (willDisappear != NULL) {
    sOriginalViewWillDisappear = (void *)method_getImplementation(willDisappear);
    method_setImplementation(willDisappear, (IMP)FBIdleViewWillDisappear);
  }
  Method navPush = class_getInstanceMethod([UINavigationController class], @selector(pushViewController:animated:));
  if (navPush != NULL) {
    sOriginalNavPushViewController = (void *)method_getImplementation(navPush);
    method_setImplementation(navPush, (IMP)FBIdleNavPushViewController);
  }
  Method navPop = class_getInstanceMethod([UINavigationController class], @selector(popViewControllerAnimated:));
  if (navPop != NULL) {
    sOriginalNavPopViewController = (void *)method_getImplementation(navPop);
    method_setImplementation(navPop, (IMP)FBIdleNavPopViewController);
  }
  Method navPopTo = class_getInstanceMethod([UINavigationController class], @selector(popToViewController:animated:));
  if (navPopTo != NULL) {
    sOriginalNavPopToViewController = (void *)method_getImplementation(navPopTo);
    method_setImplementation(navPopTo, (IMP)FBIdleNavPopToViewController);
  }
  Method navPopRoot =
  class_getInstanceMethod([UINavigationController class], @selector(popToRootViewControllerAnimated:));
  if (navPopRoot != NULL) {
    sOriginalNavPopToRootViewController = (void *)method_getImplementation(navPopRoot);
    method_setImplementation(navPopRoot, (IMP)FBIdleNavPopToRootViewController);
  }
  Method animatorStart = class_getInstanceMethod([UIViewPropertyAnimator class], @selector(startAnimation));
  if (animatorStart != NULL) {
    sOriginalAnimatorStart = (void *)method_getImplementation(animatorStart);
    method_setImplementation(animatorStart, (IMP)FBIdleAnimatorStart);
  }
  Method animatorStartDelay =
  class_getInstanceMethod([UIViewPropertyAnimator class], @selector(startAnimationAfterDelay:));
  if (animatorStartDelay != NULL) {
    sOriginalAnimatorStartAfterDelay = (void *)method_getImplementation(animatorStartDelay);
    method_setImplementation(animatorStartDelay, (IMP)FBIdleAnimatorStartAfterDelay);
  }
  Method animatorContinue = class_getInstanceMethod(
    [UIViewPropertyAnimator class],
    @selector(continueAnimationWithTimingParameters:durationFactor:)
  );
  if (animatorContinue != NULL) {
    sOriginalAnimatorContinue = (void *)method_getImplementation(animatorContinue);
    method_setImplementation(animatorContinue, (IMP)FBIdleAnimatorContinue);
  }
  Method animatorPause = class_getInstanceMethod([UIViewPropertyAnimator class], @selector(pauseAnimation));
  if (animatorPause != NULL) {
    sOriginalAnimatorPause = (void *)method_getImplementation(animatorPause);
    method_setImplementation(animatorPause, (IMP)FBIdleAnimatorPause);
  }
  Method animatorStop = class_getInstanceMethod([UIViewPropertyAnimator class], @selector(stopAnimation:));
  if (animatorStop != NULL) {
    sOriginalAnimatorStop = (void *)method_getImplementation(animatorStop);
    method_setImplementation(animatorStop, (IMP)FBIdleAnimatorStop);
  }
  // A scene comes to the foreground inactive and takes input once it activates; an app without scenes, likewise.
  FBIdleObserveNotifications(
    @[UISceneWillEnterForegroundNotification, UIApplicationWillEnterForegroundNotification],
    FBIdleBeginActivation
  );
  FBIdleObserveNotifications(
    @[
      UISceneDidActivateNotification,
      UISceneDidEnterBackgroundNotification,
      UISceneDidDisconnectNotification,
      UIApplicationDidBecomeActiveNotification,
      UIApplicationDidEnterBackgroundNotification,
    ],
    FBIdleEndActivation
  );
}

 #pragma mark - Sampling

FBIdleSyncSample FBIdleSyncSampleNow(void)
{
  uint64_t now = FBIdleNowMs();
  uint64_t wakeAt = atomic_load(&sMainWakeAtMs);
  // Main thread time in this wake, less the part spent serving a host read (finished or in progress).
  // Finished reads first: a read that finishes in between is counted at most once (`FBIdleDumpLabel` clears the
  // in-progress mark before adding it), and at worst not at all, which leaves its time counted as work.
  uint64_t finished = atomic_load(&sReadMsInWake);
  uint64_t readingSince = atomic_load(&sReadingSinceMs);
  uint64_t read = finished + (readingSince != 0 && now > readingSince ? now - readingSince : 0);
  // The observer can record a wake that began after `now` was read; that wake has done no work yet.
  uint64_t elapsed = now > wakeAt ? now - wakeAt : 0;
  bool working = atomic_load(&sMainAwake) && elapsed > read && elapsed - read >= atomic_load(&sBusyThresholdMs);
  uint64_t lastWorkEnd = atomic_load(&sMainLastWorkEndMs);
  uint64_t animationsUntil = atomic_load(&sAnimationsUntilMs);
  uint64_t lastScroll = atomic_load(&sLastScrollMs);
  uint64_t lastLayout = atomic_load(&sLastLayoutMs);
  // In progress before the end time: a frame stores its end time before it stops counting as in progress.
  bool frameInProgress = atomic_load(&sFramesInProgress) > 0;
  uint64_t lastFrame = atomic_load(&sLastFrameMs);
  uint64_t interactionResumed = atomic_load(&sInteractionResumedMs);
  // The deadline before the end: an ending transition stores its end before it clears its deadline.
  uint64_t transitionsUntil = atomic_load(&sTransitionsUntilMs);
  uint64_t transitionEnded = atomic_load(&sTransitionEndedMs);
  // Each condition holds through the settle window after it last held; one that ended after `now` was read holds.
  FBIdleSyncSample sample = {
    .mainBusy = working || lastWorkEnd + FBIdleQuietWindowMs > now,
    .animating = animationsUntil + FBIdleQuietWindowMs > now,
    .scrolling = lastScroll + FBIdleQuietWindowMs > now,
    .displayLinkActive = frameInProgress || lastFrame + FBIdleQuietWindowMs > now,
    .ignoringInteraction = atomic_load(&sIgnoringInteraction) || interactionResumed + FBIdleQuietWindowMs > now,
    .transitioning = MAX(transitionsUntil, transitionEnded) + FBIdleQuietWindowMs > now,
    .layoutActive = lastLayout + FBIdleQuietWindowMs > now,
    .lastInputAt = atomic_load(&sLastInputMs),
    .at = now,
  };
  sample.idleSince = MAX(
    MAX(MAX(lastWorkEnd, animationsUntil), MAX(lastScroll, interactionResumed)),
    MAX(MAX(lastFrame, lastLayout), MAX(transitionsUntil, transitionEnded))
  )
  + FBIdleQuietWindowMs;
  return sample;
}

void FBIdleSyncSetBusyThreshold(uint64_t milliseconds)
{
  atomic_store(&sBusyThresholdMs, milliseconds);
}

 #pragma mark - Load

// Load time is the point: the hooks must be in place before the app's first frame. Unarmed, it returns at once.
// patternlint-disable-next-line static-initializer-constructor-attribute
__attribute__((constructor)) static void FBIdleSyncLoad(void)
{
  const char *armed = getenv("IDB_IDLE_SYNC");
  if (armed == NULL || strcmp(armed, "1") != 0) {
    return;
  }
  // The launch itself is busy until the first time the main thread goes to sleep, which the observer then sees.
  uint64_t now = FBIdleNowMs();
  atomic_store(&sMainWakeAtMs, now);
  atomic_store(&sMainLastWorkEndMs, now);
  atomic_store(&sMainAwake, true);
  @autoreleasepool {
    FBIdleObserveAnimations();
    FBIdleObserveScrolling();
    FBIdleObserveLayout();
    FBIdleObserveInput();
    FBIdleObserveDisplayLinks();
    FBIdleObserveTransitions();
    // The main run loop observer is installed on the main thread once the app's run loop exists.
    dispatch_async(dispatch_get_main_queue(), ^{
      FBIdleObserveHostReads();
      FBIdleObserveMainRunLoop();
    });
    FBIdleSyncStartClient();
  }
}

#endif
