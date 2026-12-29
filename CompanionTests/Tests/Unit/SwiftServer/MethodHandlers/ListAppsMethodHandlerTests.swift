/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import CompanionLib
import Foundation
import IDBGRPCSwift
import Testing

@Suite
struct ListAppsMethodHandlerTests {

  @Test
  func aRunningAppCarriesItsPid() {
    let (state, pid) = ListAppsMethodHandler.processState(NSNumber(value: 42), fetched: true)
    #expect(state == .running)
    #expect(pid == 42)
  }

  /// The running apps were fetched and this one was not among them, so it is known not to be running.
  @Test
  func anAppAbsentFromAFetchIsNotRunning() {
    let (state, pid) = ListAppsMethodHandler.processState(NSNull(), fetched: true)
    #expect(state == .notRunning)
    #expect(pid == nil)
  }

  /// With the fetch suppressed nothing is known about the app's process.
  @Test
  func aSuppressedFetchLeavesTheStateUnknown() {
    let (state, pid) = ListAppsMethodHandler.processState(NSNull(), fetched: false)
    #expect(state == .unknown)
    #expect(pid == nil)
  }
}
