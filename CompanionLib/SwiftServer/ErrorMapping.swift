/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import FBArtifactStaging
import FBSimulatorAX
import FBSimulatorControl
import Foundation
import GRPCCore
import GRPCProtobuf

/// Turns errors a handler throws into the status the client sees.
///
/// gRPC Swift 2 maps every thrown error that is not an `RPCError` to a bare `unknown` status
/// with no message, which would discard the `NSError` descriptions the Objective-C frameworks
/// produce. This keeps `RPCError`s as thrown and gives everything else an `internalError`
/// carrying the error's description, unwrapping legacy `NSError` `userInfo` for detail. An
/// upload that could not be written to its extractor is `aborted` instead: the transfer ended.
///
/// A UI automation failure also carries whether it is safe to retry, as an `ErrorInfo` in the
/// status details, and, when the failure has one, the idb-wide `error_code` that clients can branch
/// on. Its code and message stay as they were, so clients that match on either are unaffected.
enum ErrorMapping {

  static let retryDomain = "idb"
  static let retryErrorInfoReason = "UI_AUTOMATION_FAILURE"
  static let retryVerdictKey = "retry"
  static let retryReasonKey = "retry_reason"
  static let errorCodeKey = "error_code"

  /// The idb-wide code of a failure, or nil: most failures have none. The values are stable.
  static func errorCode(for error: any Error) -> String? {
    switch error as? AXBridgeError {
    case .voiceOverOff:
      return "voiceover_off"
    case .voiceOverNotAnswering:
      return "voiceover_starting"
    default:
      return nil
    }
  }

  static func rpcError(from error: any Error) -> RPCError {
    if let rpcError = error as? RPCError {
      return rpcError
    }
    if let readerClosed = error as? ChunkSource.ReaderClosed {
      return RPCError(code: .aborted, message: readerClosed.description)
    }

    var message = error.localizedDescription
    let reported = reportedError(error)
    if type(of: reported) == NSError.self {
      // Legacy NSError from objc, we should unwrap it for more expressive error handling.
      // Don't use `is NSError` check because all swift errors bridges to NSError successfully and this check passed
      message = extractMessage(fromLegacyNSError: reported as NSError)
    }
    guard let retry = UIAutomationRetry(for: error) else {
      return RPCError(code: .internalError, message: message)
    }
    var metadata = [retryVerdictKey: retry.verdict.rawValue, retryReasonKey: retry.reason.rawValue]
    // Every failure with a code is a UI automation failure, so the code goes in the same `ErrorInfo`.
    metadata[errorCodeKey] = errorCode(for: error)
    let info = ErrorDetails.errorInfo(reason: retryErrorInfoReason, domain: retryDomain, metadata: metadata)
    return RPCError(GoogleRPCStatus(code: .internalError, message: message, details: info))
  }

  /// An unconfirmed write reports the failure it wraps, so a legacy `NSError` underneath keeps its detail.
  private static func reportedError(_ error: any Error) -> any Error {
    guard case let .writeUnconfirmed(_, _, underlying)? = error as? UIAutomationError else {
      return error
    }
    return underlying
  }

  private static func extractMessage(fromLegacyNSError error: NSError) -> String {
    var userInfo = error.userInfo

    var message: String
    if let localizedDescription = userInfo.removeValue(forKey: NSLocalizedDescriptionKey) as? String {
      message = localizedDescription
    } else {
      message = error.description
    }
    if !userInfo.isEmpty {
      message += "\nInfo: \(userInfo)"
    }
    return message
  }
}
