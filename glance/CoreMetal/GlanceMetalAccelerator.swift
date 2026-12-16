//
//  GlanceMetalAccelerator.swift
//  glance
//
//  High-speed Rec.709 ambient brightness analyzer for Apple Silicon Unified Memory.
//  Directly samples the 64×36 strided luma grid from the CGImage backing bytes on CPU (~5–10 µs),
//  eliminating the previous ~920 KB staging `memcpy` and synchronous Metal `waitUntilCompleted()` stall.
//

import CoreFoundation
import CoreGraphics
import Foundation

nonisolated final class GlanceMetalAccelerator: @unchecked Sendable {
    static let shared = GlanceMetalAccelerator()

    private init() {}

    /// Computes overall and outer-border (background) Rec.709 luma (0...1) directly from standard 8-bit 4-channel BGRA/RGBA pixels.
    /// Returns `nil` if the `CGImage` isn't a supported 32-bit RGBA/BGRA layout so callers can fall back cleanly.
    func measureLuma(of image: CGImage) -> (overall: Double, background: Double)? {
        guard image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              image.width >= 32,
              image.height >= 18
        else { return nil }

        let bitmapInfo = image.bitmapInfo
        let alphaInfo = image.alphaInfo
        let byteOrder = bitmapInfo.intersection(.byteOrderMask)

        let isBGRA: Bool
        if byteOrder == .byteOrder32Little,
           alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst || alphaInfo == .first {
            isBGRA = true
        } else if (byteOrder == .byteOrder32Big || byteOrder.rawValue == 0),
                  alphaInfo == .premultipliedLast || alphaInfo == .noneSkipLast || alphaInfo == .last {
            isBGRA = false
        } else {
            return nil
        }

        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        let requiredBytes = bytesPerRow * height
        guard bytesPerRow >= width * 4,
              requiredBytes > 0,
              let provider = image.dataProvider,
              let cfData = provider.data,
              CFDataGetLength(cfData) >= requiredBytes,
              let srcPtr = CFDataGetBytePtr(cfData)
        else { return nil }

        let gridW = min(64, width)
        let gridH = min(36, height)
        let inv255 = 1.0 / 255.0

        var overallSum = 0.0
        var overallCount = 0
        var bgSum = 0.0
        var bgCount = 0

        for gy in 0..<gridH {
            let py = min((gy * height + height / 2) / gridH, height - 1)
            let rowOffset = py * bytesPerRow
            let isTopBand = (gy * 18) < (3 * gridH)

            for gx in 0..<gridW {
                let px = min((gx * width + width / 2) / gridW, width - 1)
                let offset = rowOffset + px * 4

                let c0 = Double(srcPtr[offset])
                let c1 = Double(srcPtr[offset + 1])
                let c2 = Double(srcPtr[offset + 2])

                let r = isBGRA ? c2 : c0
                let g = c1
                let b = isBGRA ? c0 : c2

                let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) * inv255
                overallSum += luma
                overallCount += 1

                if isTopBand || (gx * 32) < (6 * gridW) || (gx * 32) >= (26 * gridW) {
                    bgSum += luma
                    bgCount += 1
                }
            }
        }

        guard overallCount > 0 else { return nil }
        let overall = min(max(overallSum / Double(overallCount), 0), 1)
        let background = bgCount > 0 ? min(max(bgSum / Double(bgCount), 0), 1) : overall
        return (overall, background)
    }
}
