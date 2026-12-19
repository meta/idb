# Idle synchronization

The `idle` capability reports when a process in the simulator is idle: its main
run loop has no work to do, no animation is running, nothing is scrolling, no
display link is delivering frames, no transition is under way, no view in a
window is moving or resizing and it accepts input. It is computed inside the
process, from load, by the trackers below.

It is armed by `IDB_IDLE_SYNC=1` in the process's launch environment. Without
it, nothing in this directory runs. A process launched with `idb launch` gets it
from `IDB_IDB_IDLE_SYNC=1` in the client's environment, which strips one `IDB_`
prefix.

## What counts as busy

| Source | How it is observed | Ignored |
|---|---|---|
| Main thread work | A run loop observer times each wake | A wake shorter than the busy threshold, 8 ms unless the host sets another (timers); display link frames are counted by their own row, however short |
| Animations | `-[CALayer addAnimation:forKey:]`, until it ends, delay included: a begin time in the layer's time, reached at the layer's effective speed, or UIKit's `delay:`, seconds from when the transaction commits; the running time is scaled by the layer's effective speed and the animation's own. Counted from when it is added and, for one added on the main thread whose time starts when its transaction commits, again from when the main run loop next goes to sleep, by which time it has committed. Keyed finite animations added while the layer or an ancestor is paused (`speed == 0`), or still running on the layer when it is paused—or on a recently tracked main-thread descendant (up to 64 distinct layers) when an ancestor is paused on the main thread—are not counted while paused and are re-measured once `-[CALayer setSpeed:]` resumes the layer and the wake's transaction commits | Running longer than 2 s or repeating forever (spinners, loops), starting more than 2 s after it is added (scheduled work), already ended, on a paused layer or at speed 0, or waiting for a begin time in the time of a layer whose time runs backwards |
| Scrolling | `-[UIScrollView setContentOffset:]` changing the offset of a scroll view in a window, which every scroll goes through: drags, deceleration and programmatic scrolls | — |
| Display links | Each frame delivered by a display link made with `+[CADisplayLink displayLinkWithTarget:selector:]` or `-[UIScreen displayLinkWithTarget:selector:]`, on whatever thread runs it: work done frame by frame from code, such as animations and script runtimes | A link slower than one frame per 50 ms (a timer); one that has delivered frames without a break for longer than 2 s (a loop): a break is the app resuming the paused link (`-[CADisplayLink setPaused:]`), or a gap between frames longer than 100 ms, or 1 s on the main thread, whose stalls the main thread row counts; `CAMetalDisplayLink` |
| Transitions | A view controller transition: the coordinator seen in `viewWillAppear:`, `viewWillDisappear:`, or animated `UINavigationController` pushes and pops (`pushViewController:animated:`, `popViewControllerAnimated:`, `popToViewController:animated:`, `popToRootViewControllerAnimated:`), until its completion runs as it finishes or is cancelled; finite running or shortly delayed `UIViewPropertyAnimator` transitions (`startAnimation`, `startAnimationAfterDelay:`, `continueAnimationWithTimingParameters:durationFactor:`) until they complete, pause, stop, or deallocate. A scene or the app coming to the foreground: `UISceneWillEnterForegroundNotification` or `UIApplicationWillEnterForegroundNotification` until it activates, goes back to the background or disconnects | One unfinished 2 s after it began (a custom transition that never completes, a scene left inactive); paused, scrubbed, stopped, non-finite, or > 2 s property animators; a view controller change made without a coordinator or animated navigation call |
| Layout | `-[CALayer setPosition:]` and `-[CALayer setBounds:]` (size) moving or resizing a `UIView` attached to a window by more than 0.5 pt on the main thread: frame-by-frame slides and incremental layout commits that do not add a `CAAnimation` or use a tracked `CADisplayLink` | Sub-0.5 pt changes; scroll offset changes (`bounds.origin`, counted by Scrolling); off-window or off-main-thread layers; work during a host accessibility read; changes to a layer that run without a 1.5 s break for longer than 2 s (tickers, progress loops), capped per layer so one looping view does not mask another view's slide |
| Ignored input | `-[UIApplication isIgnoringInteractionEvents]`, read on the main thread as each run loop wake begins and ends: the app drops touches and key presses while it holds (`beginIgnoringInteractionEvents`, and UIKit during some transitions) | — |

A host that reads the UI through the accessibility label of one of the app's
own classes names that class in `IDB_IDLE_SYNC_HOST_READ_CLASS`. Time the main
thread spends building that label is not counted as work, so the host's own
reads do not make the process look busy.

The process is idle once none of these has held for 100 ms. It is busy from load
until its main run loop first goes to sleep.

## Protocol

The `idle` capability of the Shimulator protocol (`Protocol/`,
`IdleSyncProtocol.swift`). The host serves
`/tmp/idb-shimulator-<uid>/<UDID>.idle.sock` and sends each process that
connects `{"version":1,"parameters":{"busyThresholdMs":<ms>}}`, where
`busyThresholdMs` is optional. The process reports `accepted` whenever its state
changes, with the state as the response's `payload`:

```json
{"idleSince":1793132055432,"reasons":[]}
{"reasons":["main","animation"]}
```

`idleSince` is the wall-clock time in milliseconds, which a simulator process
shares with its host, when the current idle period began; it is absent while
the process is busy. `reasons` names what keeps it busy (`main`, `animation`,
`scroll`, `interaction`, `displayLink`, `transition`, `layout`), and a host
skips a reason it does not know, while still treating the process as busy.
`lastInputAt` is when the process last finished handling the end of a touch
sequence or a key press (`-[UIApplication sendEvent:]` with every touch or press
ended or cancelled), absent until it has handled one; it does not
make the process busy. A host that keeps the latest state
therefore knows whether the process has stayed idle since any moment it cares
about. The trackers run from load, so a host that connects to a process that
has been idle for a while hears when that idle period began. After a host
changes the busy threshold, work the new one counts may have gone unrecorded,
so no idle period is dated before the process's first report under it.

The process connects when it loads, and again whenever the socket reappears,
so a host that starts later still hears from every armed process. Disconnecting
restores the default busy threshold; the trackers keep running.

The companion serves it for `accessibility_quiescence` with the `SHIMULATOR`
backend (`//xplat/idb:idb.proto`, and `SimulatorIdleSyncCommands` in
`FBSimulatorAX`).

## Cost

A process launched without `IDB_IDLE_SYNC=1` reads its environment once, at
load, and nothing more. An armed process pays for one run loop observer, the
swizzles above, a lock-free 64-layer main-thread ring of recently tracked
animated layers (deduplicated per layer by weak pointer identity, used to
promote live main-thread descendants when an ancestor pauses on the main
thread), a bounded weak watch set per paused ancestor (up to 256 descendants
per paused ancestor) feeding a weak pending-drain set (up to 1,024 entries,
drained on the main thread when a watched ancestor resumes), and a thread that
samples the trackers every 10 ms while a host is connected.
