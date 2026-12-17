/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import <SimulatorFrameworkBridgeRuntime/AccessibilityRuntime.h>
#import <SimulatorFrameworkBridgeRuntime/AccessibilitySnapshotClient.h>

NS_ASSUME_NONNULL_BEGIN

/** Owns an opaque runtime element. Only the Objective-C clients can unwrap it. */
@interface FBAXElement : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/** An absent value is an ordinary result; a nil result from a client method denotes an exception. */
@interface FBAXOptionalValue <__covariant ObjectType> : NSObject
@property (nullable, nonatomic, readonly) ObjectType value;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

@interface FBAXElementHit : NSObject
@property (nonatomic, readonly) FBAXHitTestStatus status;
@property (nullable, nonatomic, readonly) FBAXElement *element;
@property (nonatomic, readonly) pid_t owningProcessIdentifier;
@property (nullable, nonatomic, readonly, copy) NSString *failureReason;
@property (nullable, nonatomic, readonly) NSNumber *axError;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/** Children are wrapped only when the traversal asks for them. */
@interface FBAXElementRead : NSObject
@property (nonatomic, readonly) FBAXReadStatus status;
@property (nullable, nonatomic, readonly, copy) NSDictionary<NSString *, id> *attributes;
@property (nullable, nonatomic, readonly) NSError *error;
@property (nullable, nonatomic, readonly) NSNumber *axError;
- (nullable NSArray<FBAXElement *> *)childrenWithError:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/** An `FBAXQuiescenceMonitor` whose requests take wrapped elements and contain private exceptions. */
@interface FBAXQuiescenceMonitorClient : NSObject
- (nullable FBAXWriteOutcome *)requestSignal:(FBAXQuiescenceSignal)signal fromApplication:(FBAXElement *)element error:(NSError **)error;
- (void)invalidate;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

/** Each interaction contains private exceptions before returning to Swift orchestration. */
@interface FBAXClient : NSObject
@property (nonatomic, readonly) FBAXSnapshotClient *snapshots;
- (instancetype)initWithRuntime:(id<FBAXRuntime>)runtime NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (FBAXDisplayInventoryOutcome *)displayInventory;
- (FBAXSpeechOutcome *)voiceOverSpeech;

- (nullable FBAXOptionalValue<FBAXElement *> *)applicationElementForProcessIdentifier:(pid_t)pid error:(NSError **)error;
- (nullable FBAXElementRead *)readAttributes:(NSArray<NSString *> *)attributes ofElement:(FBAXElement *)element error:(NSError **)error;
/** Zero means the runtime could not attribute the element. */
- (nullable NSNumber *)owningProcessIdentifierOfElement:(FBAXElement *)element error:(NSError **)error;
- (FBXCUIElementType)elementTypeForAutomationType:(NSUInteger)automationType;
- (nullable FBAXElementHit *)hitTestAtPoint:(CGPoint)point processIdentifier:(pid_t)pid error:(NSError **)error;
- (nullable FBAXElementHit *)hitTestAtPoint:(CGPoint)point
                          processIdentifier:(pid_t)pid
                          displayIdentifier:(uint32_t)displayID
                                 clientType:(NSUInteger)clientType
                                      error:(NSError **)error;
- (nullable FBAXElementHit *)voiceOverFocusedElementWithError:(NSError **)error;
- (nullable FBAXWriteOutcome *)performAction:(FBAXAction)action onElement:(FBAXElement *)element error:(NSError **)error;
- (nullable FBAXWriteOutcome *)setValue:(id)value onElement:(FBAXElement *)element error:(NSError **)error;
- (nullable FBAXFrontmostOutcome *)windowServerFrontmostWithError:(NSError **)error;
- (nullable FBAXFrontmostOutcome *)windowServerFrontmostOnDisplay:(uint32_t)displayID error:(NSError **)error;
- (nullable FBAXFrontmostOutcome *)runningBoardFrontmostWithError:(NSError **)error;
- (nullable NSNumber *)automationModeEnabledWithError:(NSError **)error;
- (nullable NSNumber *)setAutomationModeEnabled:(BOOL)enabled error:(NSError **)error;
- (FBAXDeviceSettingMonitorOutcome *)monitorDeviceSettings:(NSArray<NSNumber *> *)settings handler:(void (^)(void))handler;
- (nullable FBAXDeviceSettingOutcome *)enabledStateForDeviceSetting:(FBAXDeviceSetting)setting error:(NSError **)error;
- (nullable FBAXDeviceSettingOutcome *)setEnabled:(BOOL)enabled forDeviceSetting:(FBAXDeviceSetting)setting error:(NSError **)error;
/** The translator's answer for `attributes`, numbers in its own vocabulary (`BridgeAXTranslatorAttribute`), keyed by the same
    numbers and detached from the runtime. A nil value means the read could not be performed. */
- (nullable FBAXOptionalValue<NSDictionary<NSNumber *, id> *> *)translatorAttributes:(NSArray<NSNumber *> *)attributes
                                                                           ofElement:(FBAXElement *)element
                                                                          clientType:(NSUInteger)clientType
                                                                               error:(NSError **)error;
/** The elements the translator answers for an element-list attribute such as its children; empty for any other answer. */
- (nullable NSArray<FBAXElement *> *)translatorElements:(NSInteger)attribute
                                              ofElement:(FBAXElement *)element
                                             clientType:(NSUInteger)clientType
                                                  error:(NSError **)error;
/** Nil when the runtime cannot observe or raised, with `*error` saying which. */
- (nullable FBAXQuiescenceMonitorClient *)quiescenceMonitorWithHandler:(FBAXQuiescenceHandler)handler error:(NSError **)error;

/** Opaque inputs prevent Swift from enumerating a dictionary before entering the exception guard. */
- (nullable FBAXOptionalValue<NSDictionary<NSString *, id> *> *)snapshotRectangleDictionary:(id)value error:(NSError **)error NS_SWIFT_NAME(snapshotRectangle(_:));
- (nullable FBAXOptionalValue<NSDictionary<NSString *, id> *> *)snapshotPointDictionary:(id)value error:(NSError **)error NS_SWIFT_NAME(snapshotPoint(_:));
- (nullable NSNumber *)matchesValue:(nullable id)value expected:(NSString *)expected error:(NSError **)error NS_SWIFT_NAME(matches(_:expected:));
/** Only a value of the requested geometry type is returned. Unsupported values are ordinary absence. */
- (nullable FBAXOptionalValue<NSValue *> *)rectangleFromValue:(id)value error:(NSError **)error;
- (nullable FBAXOptionalValue<NSValue *> *)pointFromValue:(id)value error:(NSError **)error;
- (nullable FBAXOptionalValue<NSString *> *)descriptionOfValue:(nullable id)value error:(NSError **)error;
- (nullable FBAXOptionalValue<NSString *> *)localizedDescriptionOfError:(nullable NSError *)value error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
