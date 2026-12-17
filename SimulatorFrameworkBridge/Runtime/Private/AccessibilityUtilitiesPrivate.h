/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

// Synthetic header for the AccessibilityUtilities private API used to control device-wide simulator
// accessibility settings. The framework is loaded dynamically and the class is resolved by name, so
// these declarations provide compile-time message signatures without creating link-time class references.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define FBAXPathAccessibilityUtilities \
        "/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities"

@class AXSettings;

@protocol AXSettingsClass <NSObject>
+ (nullable AXSettings *)sharedInstance;
@end

@interface AXSettings : NSObject
- (BOOL)buttonShapesEnabled;
- (BOOL)enhanceBackgroundContrastEnabled;
- (BOOL)reduceMotionEnabled;
- (void)setAutomationEnabled:(BOOL)enabled;
- (void)setButtonShapesEnabled:(BOOL)enabled;
- (void)setEnhanceBackgroundContrastEnabled:(BOOL)enabled;
- (void)setReduceMotionEnabled:(BOOL)enabled;
@end

/**
 * The accessibility client of SpringBoard's accessibility server. `unlockDevice` asks SpringBoard to unlock
 * its UI (`unlockUIFromSource:` with the Accessibility source), which on a device without a passcode
 * dismisses the lock screen and returns to whatever was in front before the lock. It answers nothing:
 * the lock state shows whether it took.
 */
@interface AXSpringBoardServer : NSObject
+ (instancetype)server;
- (void)unlockDevice;
@end

/**
 * The client of VoiceOver's accessibility server, in the VoiceOver process. VoiceOver answers only a client
 * holding the `com.apple.accessibility.api` entitlement; any other gets nil and a zero frame, the same answers
 * as when VoiceOver has nothing to report.
 */
@interface AXVoiceOverServer : NSObject
/**
 * The element VoiceOver's cursor is on, as the serialized AXUIElement `_AXUIElementCreateWithData` takes, or
 * nil when VoiceOver is off or its cursor is on nothing.
 */
- (nullable NSData *)currentFocusedElement;
/**
 * VoiceOver's record of what it spoke, newest first: one dictionary per output, with the text it spoke as
 * `combinedActionString`. VoiceOver cuts each text to
 * 64 UTF-16 code units, keeps no time for it, and starts the record again when it restarts. Nil when VoiceOver is off
 * or the client lacks the entitlement.
 */
- (nullable NSArray<NSDictionary<NSString *, id> *> *)lastSpokenContents;
@end

// `bool` rather than `BOOL`: the same in the ABI on arm64, and imported into Swift as `Bool` on every
// architecture.
typedef bool (*FBAXAccessibilitySettingGetFn)(void);
typedef void (*FBAXAccessibilitySettingSetFn)(bool enabled);

NS_ASSUME_NONNULL_END
