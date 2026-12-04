/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

import CoreVideo
@testable import FBSimulatorControl
@testable import FBSimulatorVideo
import Testing

@Suite struct OverlayCompositorTests {
  private func makeBlackPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
    ]
    let status = unsafe CVPixelBufferCreate(
      nil,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attrs as CFDictionary,
      &pixelBuffer
    )
    try #require(status == kCVReturnSuccess)
    let buffer = try #require(pixelBuffer)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let base = try #require(unsafe CVPixelBufferGetBaseAddress(buffer))
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    unsafe memset(base, 0, bytesPerRow * height)
    let pixels = unsafe base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
      for x in 0..<width {
        unsafe pixels[y * bytesPerRow + x * 4 + 3] = 255
      }
    }
    return buffer
  }

  private func bgraAt(x: Int, y: Int, in buffer: CVPixelBuffer) throws -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try #require(unsafe CVPixelBufferGetBaseAddress(buffer))
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    let pixels = unsafe base.assumingMemoryBound(to: UInt8.self)
    let offset = y * bytesPerRow + x * 4
    return (
      b: unsafe pixels[offset],
      g: unsafe pixels[offset + 1],
      r: unsafe pixels[offset + 2],
      a: unsafe pixels[offset + 3]
    )
  }

  @Test func translucentOverlayCompositesInSRGBWithoutLinearGammaInflation() throws {
    let width = 32
    let height = 32
    let source = try makeBlackPixelBuffer(width: width, height: height)
    let renderer = OverlayRenderer(width: width, height: height)
    renderer.render(overlays: [
      .rectangle(.init(x: 0, y: 0, width: Double(width), height: Double(height), rgba: [0, 255, 0, 0.15], effect: nil))
    ])

    let compositor = OverlayCompositor(edgeInsets: VideoStreamEdgeInsets(top: 0, bottom: 0, left: 0, right: 0))
    let canvas = VideoFrameSource(width: width, height: height, pixelFormat: kCVPixelFormatType_32BGRA)
    compositor.configure(sourceWidth: width, sourceHeight: height, rotation: .upright, canvas: canvas, scaleFactor: nil)
    compositor.overlayBuffer = renderer.buffer

    let composited = compositor.composite(source)
    let pixel = try bgraAt(x: width / 2, y: height / 2, in: composited)

    // 15% green in sRGB over black is ~38 (0.15 * 255), not ~103 from linear-light alpha blending.
    #expect(pixel.r == 0)
    #expect(pixel.b == 0)
    #expect(pixel.g >= 35 && pixel.g <= 42)
  }
}
