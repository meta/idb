/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import CoreMediaIO
import FBControlCore
import FBVideoCore
import Foundation
import IOKit

enum DeviceVideoError: Error {
  case microphoneAuthorizationRequired(status: AVAuthorizationStatus)
  case failedToEnableScreenCaptureDevices(status: OSStatus)
  case timedOutWaitingForCaptureDevice(timeout: TimeInterval, deviceDescription: String, screenDevices: [String], discoveryDetail: String?)
  case cannotAddDeviceInput(captureDeviceDescription: String)
}

extension DeviceVideoError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .microphoneAuthorizationRequired(let status):
      let name: String
      switch status {
      case .notDetermined: name = "notDetermined"
      case .restricted: name = "restricted"
      case .denied: name = "denied"
      case .authorized: name = "authorized"
      @unknown default: name = "unknown(\(status.rawValue))"
      }
      return
        "Microphone authorization is required to record audio from a physical iOS device (status: \(name)). Grant Microphone access to the app hosting idb_companion in System Settings > Privacy & Security > Microphone."
    case .failedToEnableScreenCaptureDevices(let status):
      return "Failed to enable Screen Capture devices with status \(status)"
    case let .timedOutWaitingForCaptureDevice(timeout, deviceDescription, screenDevices, discoveryDetail):
      let seen = screenDevices.isEmpty ? "none" : screenDevices.joined(separator: ", ")
      let detail = discoveryDetail.map { "; \($0)" } ?? ""
      return "Timed out waiting \(timeout)s for device \(deviceDescription) to have an associated capture device appear (screen capture devices seen: \(seen))\(detail)"
    case .cannotAddDeviceInput(let captureDeviceDescription):
      return "Cannot add Device Input to session for \(captureDeviceDescription)"
    }
  }
}

public final class DeviceVideo {
  private let encoder: VideoFileWriter

  // MARK: - Initialization Helpers

  private static func allowAccessToScreenCaptureDevices() throws {
    var properties = CMIOObjectPropertyAddress(
      mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var allow: UInt32 = 1
    let status = unsafe CMIOObjectSetPropertyData(
      CMIOObjectID(kCMIOObjectSystemObject),
      &properties,
      0,
      nil,
      UInt32(MemoryLayout<UInt32>.size),
      &allow
    )
    if status != 0 {
      throw DeviceVideoError.failedToEnableScreenCaptureDevices(status: status)
    }
  }

  /// Discovers the screen capture devices of attached devices: muxed external devices. Its
  /// `devices` stay current while it is held, and some macOS releases list a device's screen only
  /// once a discovery session has been held.
  private static func screenCaptureDiscovery() -> AVCaptureDevice.DiscoverySession {
    // Consumers link this library with deployment targets below macOS 14, where `.external` was
    // still `.externalUnknown`.
    let external: AVCaptureDevice.DeviceType
    if #available(macOS 14.0, *) {
      external = .external
    } else {
      external = AVCaptureDevice.DeviceType(rawValue: "AVCaptureDeviceTypeExternalUnknown")
    }
    return AVCaptureDevice.DiscoverySession(deviceTypes: [external], mediaType: .muxed, position: .unspecified)
  }

  private static func attachedAppleUSBSerials() -> Set<String> {
    var iterator: io_iterator_t = 0
    let status = unsafe IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator)
    guard status == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }

    var serials: Set<String> = []
    while case let entry = IOIteratorNext(iterator), entry != 0 {
      defer { IOObjectRelease(entry) }
      let vendor = unsafe IORegistryEntryCreateCFProperty(entry, "idVendor" as CFString, kCFAllocatorDefault, 0)
      guard (unsafe vendor?.takeRetainedValue() as? NSNumber)?.intValue == 0x05AC else { continue }
      let serial = unsafe IORegistryEntryCreateCFProperty(entry, "USB Serial Number" as CFString, kCFAllocatorDefault, 0)
      if let value = unsafe serial?.takeRetainedValue() as? String, !value.isEmpty {
        serials.insert(value)
      }
    }
    return serials
  }

  struct CaptureIdentity {
    private let identifier: String?
    private let wiredName: String?
    private let wiredNameCount: Int

    private static func usbIdentity(_ value: String) -> String {
      value.replacingOccurrences(of: "-", with: "").uppercased()
    }

    init(udid: String, coreDevices: [CoreDeviceEntry], usbSerials: Set<String>) {
      let requested = coreDevices.filter { $0.udid == udid }
      identifier = requested.count == 1 ? requested.first?.identifier : nil
      let connectedSerials = Set(usbSerials.map(Self.usbIdentity).filter { !$0.isEmpty })
      let wired = coreDevices.filter { device in
        device.isWired || device.udid.map { connectedSerials.contains(Self.usbIdentity($0)) } == true
      }
      if requested.count == 1, let device = wired.first(where: { $0.udid == udid }), let name = device.name, !name.isEmpty {
        wiredName = name
        wiredNameCount = wired.count { $0.name == name }
      } else {
        wiredName = nil
        wiredNameCount = 0
      }
    }

    var nameAmbiguity: String? {
      guard let wiredName, wiredNameCount > 1 else { return nil }
      return "\(wiredNameCount) wired devices are named '\(wiredName)'; give the requested device a unique name in Settings > General > About"
    }

    func match<Candidate>(among candidates: [Candidate], uniqueID: (Candidate) -> String, localizedName: (Candidate) -> String) -> Candidate? {
      if let identifier, let exact = candidates.first(where: { uniqueID($0).caseInsensitiveCompare(identifier) == .orderedSame }) {
        return exact
      }
      guard let wiredName, wiredNameCount == 1 else { return nil }
      let named = candidates.filter { localizedName($0) == wiredName }
      return named.count == 1 ? named.first : nil
    }
  }

  private struct CaptureTarget: Sendable {
    let udid: String
    let description: String
    let logger: any ControlCoreLogger
  }

  private static func findCaptureDevice(for device: CaptureTarget, isolation: isolated (any Actor)? = #isolation) async throws -> sending AVCaptureDevice {
    let discovery = screenCaptureDiscovery()
    if let captureDevice = AVCaptureDevice(uniqueID: device.udid) {
      return captureDevice
    }
    var coreDevices: [CoreDeviceEntry] = []
    var coreDeviceFailure: String?
    do {
      coreDevices = try await AppleDevicectlCommandExecutor.listDevices(logger: device.logger)
    } catch let cancellation as CancellationError {
      throw cancellation
    } catch {
      coreDeviceFailure = "CoreDevice identity unavailable: \(error.localizedDescription)"
    }
    let timeout = ControlCoreGlobalConfiguration.regularTimeout
    let deadline = Date().addingTimeInterval(timeout)
    while true {
      let candidates = discovery.devices
      if let captureDevice = AVCaptureDevice(uniqueID: device.udid) {
        return captureDevice
      }
      let usbSerials = candidates.isEmpty ? [] : attachedAppleUSBSerials()
      let identity = CaptureIdentity(udid: device.udid, coreDevices: coreDevices, usbSerials: usbSerials)
      if let captureDevice = identity.match(among: candidates, uniqueID: \.uniqueID, localizedName: \.localizedName) {
        return captureDevice
      }
      if Date() >= deadline {
        throw DeviceVideoError.timedOutWaitingForCaptureDevice(
          timeout: timeout, deviceDescription: device.description, screenDevices: candidates.map { "\($0.localizedName) (\($0.uniqueID))" },
          discoveryDetail: coreDeviceFailure ?? identity.nameAmbiguity)
      }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
  }

  public static func captureSession(for device: Device) async throws -> AVCaptureSession {
    let target = CaptureTarget(udid: device.udid, description: "\(device)", logger: device.logger)
    return try await captureSession(for: target)
  }

  static func createStream(for device: Device, configuration: VideoStreamConfiguration) async throws -> DeviceVideoStream {
    let target = CaptureTarget(udid: device.udid, description: "\(device)", logger: device.logger)
    return try await createStream(for: target, configuration: configuration)
  }

  @MainActor
  private static func createStream(for target: CaptureTarget, configuration: VideoStreamConfiguration) async throws -> DeviceVideoStream {
    let session = try await captureSession(for: target)
    return try DeviceVideoStream(session: session, configuration: configuration, logger: target.logger)
  }

  private static func captureSession(for device: CaptureTarget, isolation: isolated (any Actor)? = #isolation) async throws -> sending AVCaptureSession {
    try allowAccessToScreenCaptureDevices()
    let captureDevice = try await findCaptureDevice(for: device)
    let deviceInput = try AVCaptureDeviceInput(device: captureDevice)
    let session = AVCaptureSession()
    if !session.canAddInput(deviceInput) {
      throw DeviceVideoError.cannotAddDeviceInput(captureDeviceDescription: "\(captureDevice)")
    }
    session.addInput(deviceInput)
    return session
  }

  static func ensureAudioCaptureAuthorization(
    authorizationStatus: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }
  ) throws {
    let status = authorizationStatus()
    guard status == .authorized else {
      throw DeviceVideoError.microphoneAuthorizationRequired(status: status)
    }
  }

  @MainActor
  private static func createWriter(
    for target: CaptureTarget, filePath: String, recordAudio: Bool, audioOutputPath: String?
  ) async throws -> sending VideoFileWriter {
    let session = try await captureSession(for: target)
    return try VideoFileWriter(
      session: session,
      filePath: filePath,
      recordAudio: recordAudio,
      audioOutputPath: audioOutputPath,
      logger: target.logger)
  }

  /// Opens a capture session on `device`'s screen that will record to `filePath`.
  public convenience init(
    device: Device, filePath: String, recordAudio: Bool = false, audioOutputPath: String? = nil
  ) async throws {
    if recordAudio {
      try DeviceVideo.ensureAudioCaptureAuthorization()
    }
    let target = CaptureTarget(udid: device.udid, description: "\(device)", logger: device.logger)
    let encoder = try await DeviceVideo.createWriter(
      for: target, filePath: filePath, recordAudio: recordAudio, audioOutputPath: audioOutputPath)
    self.init(encoder: encoder)
  }

  private init(encoder: VideoFileWriter) {
    self.encoder = encoder
  }

  public var embeddedAudio: EmbeddedRecordedAudio? {
    encoder.embeddedAudio
  }

  public func startRecording() async throws {
    try await encoder.start()
  }

  public func stop() async throws -> URL {
    try await encoder.stop()
  }

}
