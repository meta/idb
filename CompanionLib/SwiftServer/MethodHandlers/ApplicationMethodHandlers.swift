/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBControlCore
import Foundation
import GRPCCore
import IDBGRPCSwift
import SwiftProtobuf

struct ListAppsMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_ListAppsRequest, context: ServerContext) async throws -> Idb_ListAppsResponse {
    let persistedBundleIDs = commandExecutor.storageManager.application.persistedBundleIDs
    let fetchAppProcessState = !request.suppressProcessState
    let apps = try await commandExecutor.listApps(fetchAppProcessState)

    return .with {
      $0.apps = apps.map { app, processState in
        .with {
          $0.bundleID = app.bundle.identifier
          $0.name = app.bundle.name
          $0.installType = app.installTypeString
          $0.architectures = app.bundle.binary?.architectures.map(\.rawValue) ?? []
          let (state, processID) = Self.processState(processState, fetched: fetchAppProcessState)
          $0.processState = state
          if let processID {
            $0.processIdentifier = processID
          }
          $0.debuggable = app.installType == .userDevelopment && persistedBundleIDs.contains(app.bundle.identifier)
        }
      }
    }
  }

  /// A running app's pid comes back as a number. Anything else is an app that is not running when the
  /// running apps were fetched, and an unknown state when the request suppressed that fetch.
  static func processState(
    _ processState: Any, fetched: Bool
  ) -> (Idb_InstalledAppInfo.AppProcessState, UInt64?) {
    if let processID = processState as? NSNumber {
      return (.running, processID.uint64Value)
    }
    return (fetched ? .notRunning : .unknown, nil)
  }
}

struct TerminateMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_TerminateRequest, context: ServerContext) async throws -> Idb_TerminateResponse {
    try await commandExecutor.killApplication(request.bundleID)
    return .init()
  }
}

struct UninstallMethodHandler {

  let commandExecutor: IDBCommandExecutor

  func handle(request: Idb_UninstallRequest, context: ServerContext) async throws -> Idb_UninstallResponse {
    try await commandExecutor.uninstallApplication(request.bundleID)
    return .init()
  }
}
