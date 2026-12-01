/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
@testable import FBSimulatorControl
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf
import Testing

@Suite
struct OrientationRequestTranslationTests {
  @Test
  func allReadStatesSurviveTheWire() throws {
    let cases: [(SimulatorDeviceOrientation, Idb_GetOrientationResponse.Orientation)] = [
      (.unknown, .unknown), (.portrait, .portrait), (.portraitUpsideDown, .portraitUpsideDown),
      (.landscapeLeft, .landscapeLeft), (.landscapeRight, .landscapeRight),
      (.faceUp, .faceUp), (.faceDown, .faceDown),
    ]
    for (state, expected) in cases {
      let response = OrientationMethodHandler.response(state)
      let decoded = try Idb_GetOrientationResponse(serializedBytes: response.serializedData())
      #expect(decoded.orientation == expected)
    }
  }

  @Test
  func writesPreservePhysicalDirectionNames() throws {
    let cases: [(Idb_HIDEvent.HIDOrientationType, SimulatorHIDDeviceOrientation)] = [
      (.portrait, .portrait), (.portraitUpsideDown, .portraitUpsideDown),
      (.landscapeLeft, .landscapeLeft), (.landscapeRight, .landscapeRight),
    ]
    for (input, expected) in cases {
      #expect(try OrientationMethodHandler.orientation(input) == expected)
    }
    let error = #expect(throws: (any Error).self) { try OrientationMethodHandler.orientation(.UNRECOGNIZED(99)) }
    #expect((error as? RPCError)?.code == .invalidArgument)
  }

  @Test
  func confirmedWritesPreservePhysicalDirectionNames() throws {
    let cases: [(Idb_HIDEvent.HIDOrientationType, SimulatorDeviceOrientation)] = [
      (.portrait, .portrait), (.portraitUpsideDown, .portraitUpsideDown),
      (.landscapeLeft, .landscapeLeft), (.landscapeRight, .landscapeRight),
    ]
    for (input, expected) in cases {
      #expect(try OrientationMethodHandler.deviceOrientation(input) == expected)
    }
    let error = #expect(throws: (any Error).self) { try OrientationMethodHandler.deviceOrientation(.UNRECOGNIZED(99)) }
    #expect((error as? RPCError)?.code == .invalidArgument)
  }

  @Test
  func confirmationSurvivesTheWire() throws {
    let configuration = SimulatorDisplayConfiguration(generation: 1, displays: [], active: .unresolved, phase: .settled)
    let cases: [(SimulatorOrientationApplication, Idb_PostureConfirmation)] = [
      (.applied(configuration), .applied), (.unobservable(configuration), .unobservable),
    ]
    for (application, expected) in cases {
      let response = Idb_SetOrientationResponse.with { $0.confirmation = Idb_PostureConfirmation(application) }
      #expect(try Idb_SetOrientationResponse(serializedBytes: response.serializedData()).confirmation == expected)
    }
  }

  @Test
  func hingeAngleOutsideTheHingeRangeIsAnInvalidArgument() throws {
    #expect(try SetHingeAngleMethodHandler.angle(130).degrees == 130)
    for degrees in [-1, 181, Double.nan] {
      let error = #expect(throws: (any Error).self) { try SetHingeAngleMethodHandler.angle(degrees) }
      #expect((error as? RPCError)?.code == .invalidArgument, "\(degrees)")
    }
  }
}
