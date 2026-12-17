/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <Foundation/Foundation.h>

@class FBAXSpeechOutcome;

NS_ASSUME_NONNULL_BEGIN

/** Runs synchronously off the main queue, rethrowing any exception on the calling thread. */
void FBAXBridgeRunOffMainQueue(dispatch_block_t block);

/** How application accessibility is watched after an assistive technology turns off. */
typedef struct {
  /** The most the write waits. */
  double seconds;
  /** Once the technology's processes are gone, how far apart the two reads that end the wait must be. */
  double stable;
  double interval;
  /** The clock and the sleep the watch uses; `NULL` for the real ones. */
  double(*_Nullable now)(void);
  void(*_Nullable sleep)(double seconds);
} FBAXApplicationAccessibilityWatch;

/**
 * Up to six seconds, ending half a second after the technology's processes have gone, at 50 ms. VoiceOver's
 * have been seen to exit about 3 s after it is turned off, and about 4.5 s after when it is turned off while
 * still starting; the preference is cleared again as they exit.
 */
extern const FBAXApplicationAccessibilityWatch FBAXApplicationAccessibilityDefaultWatch;

/**
 * A boolean `com.apple.Accessibility` preference as the preferences daemon stores it, which can differ from
 * the value libAccessibility's `_AXS…Enabled` getters cached in a long-lived process. NO when unset or neither
 * a boolean nor a number.
 */
bool FBAXStoredAccessibilityPreference(NSString *key);

/** Whether a process is running, as far as the process table could be read. */
typedef NS_ENUM(NSInteger, FBAXProcessPresence) {
  /** The process table could not be read. */
  FBAXProcessPresenceUnknown,
  FBAXProcessPresenceRunning,
  FBAXProcessPresenceGone,
};

/** Whether a process of this simulator, a child of this process's launchd, has the command name `name`. */
FBAXProcessPresence FBAXSimulatorProcessPresence(const char *name);

/** The entry points `FBAXSetAssistiveTechnologyKeepingApplicationAccessibility` uses; any may be `NULL`. */
typedef struct {
  /** The technology's own enabled state. */
  bool(*_Nullable technologyEnabled)(void);
  /** Whether the technology's process is running. */
  FBAXProcessPresence(*_Nullable technologyPresence)(void);
  bool(*_Nullable storedApplicationAccessibilityEnabled)(void);
  void(*_Nullable setApplicationAccessibilityEnabled)(bool enabled);
} FBAXAssistiveTechnologyFunctions;

/**
 * Turns an assistive technology on or off with `write`, leaving application accessibility as it was.
 *
 * Turning an assistive technology off makes libAccessibility recompute application accessibility
 * (`ApplicationAccessibilityEnabled` and `AccessibilityEnabled`), and it turns it off when nothing it counts
 * still needs it, even when a reader such as the host's accessibility translator turned it on. An
 * application launched while it is off exposes an empty accessibility tree.
 *
 * The preference is cleared when the technology is written off and again when its processes exit, seconds
 * later, and this process's cached value sees neither. So the stored value is read, and a setter that skips a
 * write the cache says is already made is made to write by turning it off first. When application
 * accessibility was on and the technology was on before an off write, the write waits, turning it back on
 * whenever it reads off, until the technology's process has been seen running and then gone and two reads
 * `watch.stable` apart find it on, or at most `watch.seconds`. A process never seen running, or a process table
 * that cannot be read, keeps the wait going to the bound, as does a missing `technologyPresence`; this process
 * may not outlive the call, so nothing is left to watch after it returns.
 *
 * Turning a technology off that `technologyEnabled` reports already off writes nothing, since the write alone
 * makes libAccessibility recompute application accessibility. Returns NO when application accessibility was on
 * and is off when the wait ends, YES otherwise. A write that turns a technology on is not watched. Without the
 * stored read or the setter, only the write happens.
 */
BOOL FBAXSetAssistiveTechnologyKeepingApplicationAccessibility(void (*write)(bool enabled),
                                                               bool enabled,
                                                               FBAXAssistiveTechnologyFunctions functions,
                                                               FBAXApplicationAccessibilityWatch watch);

/** Whether this process's code signature grants an entitlement, as far as it could be read. */
typedef NS_ENUM(NSInteger, FBAXEntitlementPresence) {
  /** The signature's entitlements could not be read. */
  FBAXEntitlementPresenceUnknown,
  FBAXEntitlementPresenceGranted,
  FBAXEntitlementPresenceAbsent,
};

/**
 * Whether the main executable's entitlements grant `key` with a true value. A simulator process carries its
 * entitlements in its own `__TEXT,__entitlements` section, so this reads that section.
 */
FBAXEntitlementPresence FBAXMainExecutableEntitlement(NSString *key);

/** What asking VoiceOver's server (`AXVoiceOverServer`) came to. */
typedef NS_ENUM(NSInteger, FBAXVoiceOverAnswerStatus) {
  /** VoiceOver is off. */
  FBAXVoiceOverAnswerStatusOff,
  /** VoiceOver did not answer, as while it starts; `failure` says how. */
  FBAXVoiceOverAnswerStatusNotAnswering,
  /** The question could not be asked or the answer cannot be trusted; `failure` says why. */
  FBAXVoiceOverAnswerStatusFailed,
  /** VoiceOver answered with `value`, which is nil when it has nothing to answer with. */
  FBAXVoiceOverAnswerStatusAnswered,
};

/** What VoiceOver's server answered, for the cursor read and the speech read alike. */
@interface FBAXVoiceOverAnswer : NSObject

@property (nonatomic, readonly, assign) FBAXVoiceOverAnswerStatus status;
@property (nullable, nonatomic, readonly, strong) id value;
@property (nullable, nonatomic, readonly, copy) NSString *failure;

- (instancetype)initWithStatus:(FBAXVoiceOverAnswerStatus)status value:(nullable id)value failure:(nullable NSString *)failure NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

/**
 * What a nil answer from VoiceOver's server means. The server answers nil in three cases that look alike: it has
 * nothing to answer with, the client lacks `com.apple.accessibility.api`, or VoiceOver's process (`vot`) is not
 * serving yet. Only the first is an answer; a `vot` not running yet is VoiceOver still starting.
 */
FBAXVoiceOverAnswer *FBAXVoiceOverNilAnswer(FBAXEntitlementPresence entitlement, FBAXProcessPresence voiceOver);

/** How long a read of VoiceOver's server waits for VoiceOver to answer. */
typedef struct {
  /** A nil answer that took at least this long is VoiceOver not replying, not VoiceOver answering nil. */
  double noReplySeconds;
  /** How long to keep asking a VoiceOver that does not reply. */
  double waitSeconds;
  double interval;
  /** The clock and the sleep the wait uses; `NULL` for the real ones. */
  double(*_Nullable now)(void);
  void(*_Nullable sleep)(double seconds);
} FBAXVoiceOverReplyWait;

/**
 * No-reply at 0.75 s, asking for up to 4 s, every 0.25 s. Straight after VoiceOver is turned on its server
 * answers nil after 1.0 s while it starts, then answers within 2-450 ms from 1.5 s on.
 */
extern const FBAXVoiceOverReplyWait FBAXVoiceOverReplyDefaultWait;

/** What a read of VoiceOver's server got back. */
@interface FBAXVoiceOverServerReply : NSObject

/** What VoiceOver answered, or nil. */
@property (nullable, nonatomic, readonly, strong) id answer;

/** Whether VoiceOver replied: a nil `answer` it replied with is VoiceOver answering nil. */
@property (nonatomic, readonly, assign) BOOL answered;

- (instancetype)initWithAnswer:(nullable id)answer answered:(BOOL)answered NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

/** Asks `read` until VoiceOver replies or `wait.waitSeconds` passes. */
FBAXVoiceOverServerReply *FBAXReadVoiceOverServer(id _Nullable (^read)(void), FBAXVoiceOverReplyWait wait);

/**
 * The entries of VoiceOver's spoken record, as `-[AXVoiceOverServer lastSpokenContents]` answers it, or a failure
 * naming what in the answer is not a record. An output VoiceOver recorded without text played only a sound
 * and is left out.
 */
FBAXSpeechOutcome *FBAXSpeechOutcomeFromRecord(id _Nullable record);

NS_ASSUME_NONNULL_END
