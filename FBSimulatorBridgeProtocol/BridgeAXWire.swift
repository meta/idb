/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import Foundation

/// Accessibility vocabulary shared by the macOS host and simulator guest.
public enum BridgeAXWire {

  /// Per-node attribute keys — the exact keys `_XCTD_fetchAttributes:forElement:` accepts and echoes
  /// back in its per-element result dictionary.
  @frozen public enum Node: String, Codable, Sendable {
    case elementType = "XC_kAXXCAttributeElementType"
    case elementBaseType = "XC_kAXXCAttributeElementBaseType"
    case label = "XC_kAXXCAttributeLabel"
    case value = "XC_kAXXCAttributeValue"
    case identifier = "XC_kAXXCAttributeIdentifier"
    case frame = "XC_kAXXCAttributeFrame"
    case automationType = "XC_kAXXCAttributeAutomationType"
    /// The `UIAccessibilityTraits` bitmask, as XCTest's vocabulary answers it. The same number as the
    /// translator's `traits`.
    case xcTraits = "XC_kAXXCAttributeTraits"
    case children = "XC_kAXXCAttributeChildren"
    case windowDisplayID = "XC_kAXXCAttributeWindowDisplayId"
    /// Whether the accessibility server believes a touch reaches this element at all. The primitive
    /// XCUITest's `isHittable` is built on — *not* "is on screen": a full-screen container that passes
    /// touches through to its children reports `false`.
    case isVisible = "XC_kAXXCAttributeIsVisible"
    /// The point the accessibility server believes a touch actually reaches, or `(-1, -1)` when it
    /// believes none does. For a partially covered element this is *not* the centre, which is the whole
    /// signal: tapping the centre lands on whatever covers it.
    case visiblePoint = "XC_kAXXCAttributeVisiblePoint"
    /// The element's own centre. Read only to compare against `visiblePoint`; a divergence identifies a
    /// partially covered element.
    case centerPoint = "XC_kAXXCAttributeCenterPoint"
    case userInteractionEnabled = "XC_kAXXCAttributeIsUserInteractionEnabled"
    /// What a display-wide hit-test at an unreachable element's centre found. Reader-derived, not an
    /// `XC_kAXXC*` attribute: the guest hit-tests inline while it walks, sparing the host a round trip per
    /// unreachable element.
    case explainedBy = "FBExplainedBy"
    /// Whether the element is enabled, as the accessibility translator answers it. Reader-namespaced:
    /// XCTest's vocabulary has no counterpart, so only a read through the translator's vocabulary
    /// carries this key, and every other read reports `enabled` as an explicit null.
    case isEnabled = "FBIsEnabled"
    /// The translator's `role`, as the translator's own integer.
    ///
    /// Deliberately *not* mapped onto `elementType`, which carries `XCUIElementType` names: the mapping
    /// from these integers onto those names is only partly known.
    /// `AXRoleVocabulary.name(forTranslatorRole:)` maps the identified integers; the rest ride the
    /// wire unmapped.
    case translatorRole = "FBTranslatorRole"
    /// The translator's `subrole`, as its own integer. It refines the role rather than replacing it: a
    /// toggle is a check box with a switch subrole, a search field a text field with a search subrole.
    /// `AXRoleVocabulary.name(forTranslatorSubrole:)` maps the identified integers.
    case translatorSubrole = "FBTranslatorSubrole"
    /// The `UIAccessibilityTraits` bitmask, as the translator answers it. Carried raw: the trait
    /// constants live in a macOS-only header the guest cannot import, so the host decodes it.
    case traits = "FBTraits"
    /// A per-element identity from the translator, stable while the element lives — so two reads can be
    /// compared element by element. The `XC_kAXXCAttribute*` namespace has no counterpart.
    case elementIdentity = "FBElementIdentity"
    case attributeReadFailures = "FBAttributeReadFailures"

    /// The attribute list a read requests for each element when it names none of its own. Membership
    /// *and* order are part of the contract: the guest fetches and echoes back exactly this sequence.
    ///
    /// A read may name a different list through `Request.attributes`; both sides fall back to this
    /// when it does not.
    public static let defaultFetchList: [String] = [
      elementType, elementBaseType, label, value, identifier, frame, automationType, xcTraits, children,
    ].map(\.rawValue)

    /// The attributes `AXKeys.interactable` is derived from. Fetched only when that key is requested.
    public static let interactableAttributes: [Node] = [.isVisible, .visiblePoint, .centerPoint, .userInteractionEnabled]

  }

  /// Top-level keys of the guest's `{ ok, tree | error, ... }` response envelope, parsed by
  /// `AXTreeRead`.
  @frozen public enum Envelope: String, Codable, Sendable {
    case method
    case ok
    case enabled
    case error
    case errorKind = "error_kind"
    case empty
    case truncated
    case tree
    case pid
    case modal
    case automation
    case phases
    case effect
    case axError = "ax_error"
    case timeoutSeconds = "timeout_seconds"
    /// On an `application_not_responding` failure: the application is still working on an earlier read
    /// that did not answer in time, so this one was refused without asking it anything larger.
    case outstanding
  }

  /// Keys of the envelope's `phases` object — what the guest measured of its own work. The host's own
  /// phases are not here: it measures those itself.
  @frozen public enum Phase: String, Codable, Sendable {
    case traverse = "traverse_ms"
    case machRoundTrips = "mach_round_trips"
  }

  /// Keys of the envelope's `automation` object: the device's accessibility automation mode as it stood
  /// for the read, and whether the read changed it.
  @frozen public enum Automation: String, Codable, Sendable {
    case enabled
    case asserted
  }

  /// What class of thing went wrong, as the guest's `error_kind` reports it.
  ///
  /// The kind decides what the host *tells* the caller — which typed error it raises and whether any
  /// remedy applies — while the envelope's `error` carries the detail. An unknown or absent kind
  /// degrades to a generic reader failure rather than failing to parse.
  @frozen public enum ErrorKind: String, Codable, Sendable, CaseIterable {
    /// The process has no accessibility server: a dead pid, or a process that is not an application.
    case applicationUnavailable = "application_unavailable"
    /// The process has one and it did not answer in time — alive but busy, suspended or wedged.
    case applicationNotResponding = "application_not_responding"
    /// The selected frontmost strategy could not name an application.
    case frontmostUnresolved = "frontmost_unresolved"
    /// The guest could not bind the private frameworks it reads through, so no request can be served.
    case readerUnavailable = "reader_unavailable"
    /// The request was malformed — an unknown verb, or a missing or wrongly-typed argument.
    case badRequest = "bad_request"
    /// A write was refused before it was attempted: the element found at the point is not the one the
    /// caller named. Distinct from `badRequest` because the request was well-formed — the screen moved.
    case assertionFailed = "assertion_failed"
    /// The accessibility runtime reported an error that none of the other kinds name. The envelope's
    /// `ax_error` carries the AXError when the runtime gave one.
    case runtimeFailed = "runtime_failed"
    /// The guest cannot do what was asked on this simulator: its runtime lacks the capability, such as
    /// display discovery, or a window it would scope by reports no display.
    case capabilityUnavailable = "capability_unavailable"
    /// VoiceOver is off, so it cannot answer a VoiceOver read: its cursor or what it spoke.
    case voiceOverOff = "voiceover_off"
    /// VoiceOver is on and did not answer a VoiceOver read in time, as while it starts.
    case voiceOverNotAnswering = "voiceover_not_answering"
  }

  /// What a failed write did to the application, as the guest's `effect` reports it. Absent means
  /// `unknown`: that is all an older guest could have said.
  @frozen public enum Effect: String, Codable, Sendable, CaseIterable {
    /// Nothing was sent: the write failed while finding or checking its target.
    case none
    /// The write was sent and the runtime did not confirm it, so it may or may not have landed.
    case unknown
  }

  /// The guest verbs — the one-shot CLI subcommand and the persistent-transport `verb` value share this
  /// spelling.
  @frozen public enum Verb: String, Codable, Sendable, CaseIterable {
    case displays
    case describe
    case hitTest = "hittest"
    case perform
    case setValue = "setvalue"
    case settingsGet = "settings-get"
    case settingsSet = "settings-set"
    /// Publishes the authoritative current value, then changed values after device notifications.
    case settingsObserve = "settings-observe"
    /// Streams an application's quiescence as `Quiescence` events until the peer disconnects or an
    /// explicitly named application exits. Addressed like `describe`: a pid, or the frontmost application,
    /// which the stream follows as it changes.
    case quiet
    /// Reads the element VoiceOver's cursor is on, as `hittest` reads the element at a point.
    case voiceOverFocus = "voiceover-focus"
    /// Reads VoiceOver's record of what it spoke, newest first.
    case voiceOverSpeech = "voiceover-speech"
  }

  /// The fields of a request, in both spellings the guest accepts them in.
  ///
  /// One case per field: the persistent transport sends JSON and the one-shot transport sends argv for
  /// the *same* request, so the two renderings are declared together and cannot drift.
  @frozen public enum Request: String, Codable, Sendable, CaseIterable {
    case verb
    case pid
    case displayID
    case maxDepth
    case maxNodes
    /// Whether this read wants the device in accessibility automation mode. Tri-state: omitted means
    /// observe without touching the device, which is what a host predating the field sends; `true` and
    /// `false` each assert that state. Omitted and `false` are different requests.
    case automationMode
    /// Which walk a read runs: a `BridgeAXTraversal` raw value. Required on every read.
    case traversal
    /// The assistive client the guest's translator requests claim to come from: a `BridgeAXClientType` raw
    /// value. Required on every read and hit-test; `noClient` (0) claims none.
    case clientType
    /// The attributes the guest fetches per element. Omitted for a default read; the guest falls back
    /// to `Node.defaultFetchList`.
    case attributes
    /// Asks the guest to explain each unreachable element by hit-testing its centre. Omitted unless
    /// `occludedBy` was requested, so a read that does not want the explanation does not pay for it.
    case explainUnreachable
    case x
    case y
    case method
    case action
    case value
    case setting
    case enabled
    case assertKey
    case assertValue
    /// How long a quiescence signal must go unanswered before it counts as busy. Omitted means
    /// `Quiescence.defaultBusyThresholdMs`.
    case busyThresholdMs
    /// How long every quiescence signal must stay answered before the application counts as quiet.
    /// Omitted means `Quiescence.defaultQuietWindowMs`.
    case quietWindowMs

    /// The JSON object key the persistent transport sends this field under.
    public var key: String { rawValue }

    /// The argv flag the one-shot transport sends it as, or nil for the one field that is not an option:
    /// the verb, which the CLI takes as its subcommand.
    public var flag: String? {
      switch self {
      case .verb: nil
      case .pid: "--pid"
      case .displayID: "--display-id"
      case .maxDepth: "--max-depth"
      case .maxNodes: "--max-nodes"
      case .automationMode: "--automation-mode"
      case .traversal: "--traversal"
      case .clientType: "--client-type"
      case .attributes: "--attributes"
      case .explainUnreachable: "--explain-unreachable"
      case .x: "--x"
      case .y: "--y"
      case .method: "--method"
      case .action: "--action"
      case .value: "--value"
      case .setting: "--setting"
      case .enabled: "--enabled"
      case .assertKey: "--assert-key"
      case .assertValue: "--assert-value"
      case .busyThresholdMs: "--busy-threshold-ms"
      case .quietWindowMs: "--quiet-window-ms"
      }
    }

    /// This field as the flag/value pair the guest's argv parser reads, which takes its arguments strictly
    /// two at a time — so a field that is not an option contributes neither half rather than a stray one.
    public func argument(_ value: String) -> [String] {
      guard let flag else {
        return []
      }
      return [flag, value]
    }
  }

  /// The semantic actions a `perform` can ask for.
  ///
  /// These are accessibility actions the application runs itself, not synthesized touches — the guest
  /// hands the numeric identifier to the AX runtime, and the element's own implementation decides what
  /// happens.
  @frozen public enum Action: String, Codable, Sendable, CaseIterable {
    /// Activate the element — the semantic equivalent of tapping it.
    case press
    case scrollUp = "scroll-up"
    case scrollDown = "scroll-down"
    case scrollLeft = "scroll-left"
    case scrollRight = "scroll-right"
    /// Bring the element into its scroll container's viewport.
    case scrollToVisible = "scroll-to-visible"
  }

  /// The events emitted by a device-settings stream.
  public enum Settings {
    public enum Key: String, Codable, Sendable, CaseIterable {
      case event
      case settings
    }

    public enum Event: String, Codable, Sendable, CaseIterable {
      case snapshot
    }
  }

  /// The events a `quiet` stream writes, one per frame, each an `{ok: true, event, pid, ...}` envelope. A
  /// failure is an ordinary `{ok: false, error, error_kind}` envelope, and ends the stream.
  public enum Quiescence {
    /// Settled replies take about a millisecond, so a signal still unanswered after this is waiting on the
    /// application rather than on the round trip.
    public static let defaultBusyThresholdMs = 20
    public static let defaultQuietWindowMs = 250

    @frozen public enum Key: String, Codable, Sendable, CaseIterable {
      case event
      case state
      /// The signals holding a `busy` state, as `Signal` values.
      case signals
    }

    @frozen public enum Event: String, Codable, Sendable, CaseIterable {
      /// The application's `State`, written first once it is known and then on every change.
      case state
      /// A touch sequence finished. Informational: it does not affect the state.
      case touchesCompleted = "touches_completed"
      /// A stream following the frontmost application moved to a new one, named by `pid`. The state starts
      /// over for it.
      case targetChanged = "target_changed"
      /// The application a stream was opened for exited. The last event of that stream.
      case targetExited = "target_exited"
    }

    @frozen public enum State: String, Codable, Sendable, CaseIterable {
      /// At least one signal has gone unanswered for longer than the busy threshold.
      case busy
      /// No signal is busy, but they have not all been answered for the whole quiet window.
      case settling
      /// Every signal has been answered for at least the quiet window.
      case quiet
    }

    @frozen public enum Signal: String, Codable, Sendable, CaseIterable {
      /// The application's main run loop has gone idle.
      case runLoopIdle = "run_loop_idle"
      /// No animation is running in the application.
      case animationsInactive = "animations_inactive"
    }
  }
}
